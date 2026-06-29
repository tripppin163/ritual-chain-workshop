// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AIBountyJudge} from "./AIBountyJudge.sol";

/// @title Reveal-case test suite for the commit-reveal bounty judge.
/// @notice Covers the full lifecycle plus every way a reveal can go wrong, the
///         "answers stay hidden during commit" invariant, and the
///         commitment-copying attack that the msg.sender binding defeats.
contract AIBountyJudgeTest is Test {
    AIBountyJudge internal judge;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant REWARD = 1 ether;
    uint256 internal commitDeadline;
    uint256 internal revealDeadline;

    // Mirrors AIBountyJudge.ConvoHistory so we can ABI-encode the mocked LLM
    // precompile return value with the exact tuple layout judgeAll decodes.
    struct Convo {
        string storageType;
        string path;
        string secretsName;
    }

    function setUp() public {
        judge = new AIBountyJudge();
        vm.warp(1_000_000);
        commitDeadline = block.timestamp + 1 hours;
        revealDeadline = commitDeadline + 1 hours;
        vm.deal(owner, 100 ether);
    }

    // ----------------------------- helpers ----------------------------- //

    function _createBounty() internal returns (uint256 id) {
        vm.prank(owner);
        id = judge.createBounty{value: REWARD}(
            "Best gas optimization",
            "Judge by correctness then gas saved.",
            commitDeadline,
            revealDeadline
        );
    }

    function _commit(
        uint256 id,
        address who,
        string memory answer,
        bytes32 salt
    ) internal returns (bytes32 commitment) {
        commitment = judge.computeCommitment(answer, salt, who, id);
        vm.prank(who);
        judge.submitCommitment(id, commitment);
    }

    /// @dev Mock the LLM precompile (0x0802). `_executePrecompile` decodes the
    ///      raw return as (bytes simmed, bytes actual); judgeAll then decodes
    ///      `actual` as (bool, bytes, bytes, string, ConvoHistory).
    function _mockJudge(uint256 winnerIndex) internal {
        bytes memory completion = bytes(
            string.concat(
                '{"winnerIndex":',
                vm.toString(winnerIndex),
                ',"summary":"ok"}'
            )
        );
        bytes memory actualOutput = abi.encode(
            false,
            completion,
            bytes(""),
            string(""),
            Convo("", "", "")
        );
        bytes memory raw = abi.encode(bytes(""), actualOutput);
        vm.mockCall(address(0x0802), "", raw);
    }

    function _err(string memory m) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", m);
    }

    // --------------------------- happy path ---------------------------- //

    function test_FullLifecyclePaysWinner() public {
        uint256 id = _createBounty();
        bytes32 saltA = keccak256("alice-salt");
        bytes32 saltB = keccak256("bob-salt");

        _commit(id, alice, "alice answer", saltA);
        _commit(id, bob, "bob answer", saltB);

        // Reveal phase.
        vm.warp(commitDeadline);
        vm.prank(alice);
        judge.revealAnswer(id, "alice answer", saltA);
        vm.prank(bob);
        judge.revealAnswer(id, "bob answer", saltB);

        AIBountyJudge.BountyView memory v = judge.getBounty(id);
        assertEq(v.submissionCount, 2);
        assertEq(v.revealedCount, 2);

        // Judge after the reveal window closes.
        vm.warp(revealDeadline);
        _mockJudge(0);
        vm.prank(owner);
        judge.judgeAll(id, hex"00");

        uint256 balBefore = alice.balance;
        vm.prank(owner);
        judge.finalizeWinner(id, 0);
        assertEq(alice.balance, balBefore + REWARD);

        v = judge.getBounty(id);
        assertTrue(v.judged);
        assertTrue(v.finalized);
        assertEq(v.winnerIndex, 0);
    }

    // -------------------- the core privacy invariant ------------------- //

    function test_AnswerStaysHiddenDuringCommitPhase() public {
        uint256 id = _createBounty();
        _commit(id, alice, "super secret answer", keccak256("s"));

        (
            address submitter,
            bytes32 commitment,
            string memory answer,
            bool revealed
        ) = judge.getSubmission(id, 0);

        assertEq(submitter, alice);
        assertTrue(commitment != bytes32(0));
        assertEq(bytes(answer).length, 0, "answer must be empty pre-reveal");
        assertFalse(revealed);
    }

    // --------------------------- reveal cases -------------------------- //

    function test_RevertWhen_RevealWrongSalt() public {
        uint256 id = _createBounty();
        _commit(id, alice, "answer", keccak256("right"));
        vm.warp(commitDeadline);

        vm.prank(alice);
        vm.expectRevert(_err("commitment mismatch"));
        judge.revealAnswer(id, "answer", keccak256("wrong"));
    }

    function test_RevertWhen_RevealWrongAnswer() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "real answer", salt);
        vm.warp(commitDeadline);

        vm.prank(alice);
        vm.expectRevert(_err("commitment mismatch"));
        judge.revealAnswer(id, "tampered answer", salt);
    }

    function test_RevertWhen_RevealBeforeCommitDeadline() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);

        // still in the commit phase
        vm.prank(alice);
        vm.expectRevert(_err("reveal not started"));
        judge.revealAnswer(id, "answer", salt);
    }

    function test_RevertWhen_RevealAfterRevealDeadline() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);

        vm.warp(revealDeadline); // reveal window is [commitDeadline, revealDeadline)
        vm.prank(alice);
        vm.expectRevert(_err("reveal phase closed"));
        judge.revealAnswer(id, "answer", salt);
    }

    function test_RevertWhen_DoubleReveal() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);
        vm.warp(commitDeadline);

        vm.prank(alice);
        judge.revealAnswer(id, "answer", salt);

        vm.prank(alice);
        vm.expectRevert(_err("already revealed"));
        judge.revealAnswer(id, "answer", salt);
    }

    function test_RevertWhen_RevealWithoutCommit() public {
        uint256 id = _createBounty();
        vm.warp(commitDeadline);

        vm.prank(alice);
        vm.expectRevert(_err("no commitment"));
        judge.revealAnswer(id, "answer", keccak256("salt"));
    }

    // --------------------------- commit cases -------------------------- //

    function test_RevertWhen_CommitAfterDeadline() public {
        uint256 id = _createBounty();
        vm.warp(commitDeadline);

        vm.prank(alice);
        vm.expectRevert(_err("commit phase closed"));
        judge.submitCommitment(id, keccak256("c"));
    }

    function test_RevertWhen_CommitTwice() public {
        uint256 id = _createBounty();
        _commit(id, alice, "answer", keccak256("salt"));

        vm.prank(alice);
        vm.expectRevert(_err("already committed"));
        judge.submitCommitment(id, keccak256("other"));
    }

    function test_RevertWhen_EmptyCommitment() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        vm.expectRevert(_err("empty commitment"));
        judge.submitCommitment(id, bytes32(0));
    }

    // ---------------------------- judge cases -------------------------- //

    function test_RevertWhen_JudgeBeforeRevealOver() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);
        vm.warp(commitDeadline);
        vm.prank(alice);
        judge.revealAnswer(id, "answer", salt);

        _mockJudge(0);
        vm.prank(owner);
        vm.expectRevert(_err("reveal not over"));
        judge.judgeAll(id, hex"00");
    }

    function test_RevertWhen_NonOwnerJudges() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);
        vm.warp(commitDeadline);
        vm.prank(alice);
        judge.revealAnswer(id, "answer", salt);
        vm.warp(revealDeadline);

        _mockJudge(0);
        vm.prank(alice);
        vm.expectRevert(_err("not bounty owner"));
        judge.judgeAll(id, hex"00");
    }

    function test_RevertWhen_JudgeWithNoRevealedAnswers() public {
        uint256 id = _createBounty();
        _commit(id, alice, "answer", keccak256("salt")); // committed, never revealed
        vm.warp(revealDeadline);

        _mockJudge(0);
        vm.prank(owner);
        vm.expectRevert(_err("no revealed answers"));
        judge.judgeAll(id, hex"00");
    }

    // --------------------------- finalize cases ------------------------ //

    function test_RevertWhen_FinalizeNonRevealedWinner() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salt");
        _commit(id, alice, "answer", salt);
        _commit(id, bob, "bob answer", keccak256("bob")); // bob never reveals
        vm.warp(commitDeadline);
        vm.prank(alice);
        judge.revealAnswer(id, "answer", salt);
        vm.warp(revealDeadline);

        _mockJudge(1); // AI (mock) names bob, index 1, who didn't reveal
        vm.prank(owner);
        judge.judgeAll(id, hex"00");

        vm.prank(owner);
        vm.expectRevert(_err("winner not revealed"));
        judge.finalizeWinner(id, 1);
    }

    // ----------------- security: commitment-copying attack ------------- //

    function test_CommitmentCopyingAttackFails() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("alice-salt");
        bytes32 aliceCommitment = judge.computeCommitment(
            "alice's winning answer",
            salt,
            alice,
            id
        );

        vm.prank(alice);
        judge.submitCommitment(id, aliceCommitment);

        // Bob copies Alice's commitment hash verbatim.
        vm.prank(bob);
        judge.submitCommitment(id, aliceCommitment);

        vm.warp(commitDeadline);

        // Alice reveals normally.
        vm.prank(alice);
        judge.revealAnswer(id, "alice's winning answer", salt);

        // Bob now knows Alice's answer + salt (they are public) but still cannot
        // reveal: the commitment is bound to Alice's address, not his.
        vm.prank(bob);
        vm.expectRevert(_err("commitment mismatch"));
        judge.revealAnswer(id, "alice's winning answer", salt);
    }

    // ------------------------------ fuzz ------------------------------- //

    function testFuzz_CommitRevealRoundtrip(
        string calldata answer,
        bytes32 salt
    ) public {
        vm.assume(bytes(answer).length <= judge.MAX_ANSWER_LENGTH());

        uint256 id = _createBounty();
        bytes32 c = judge.computeCommitment(answer, salt, alice, id);
        vm.prank(alice);
        judge.submitCommitment(id, c);

        vm.warp(commitDeadline);
        vm.prank(alice);
        judge.revealAnswer(id, answer, salt);

        (, , string memory got, bool revealed) = judge.getSubmission(id, 0);
        assertEq(got, answer);
        assertTrue(revealed);
    }

    // --------------------------- create cases -------------------------- //

    function test_RevertWhen_RevealDeadlineBeforeCommit() public {
        vm.deal(owner, 10 ether);
        vm.prank(owner);
        vm.expectRevert(_err("reveal must follow commit"));
        judge.createBounty{value: REWARD}(
            "t",
            "r",
            commitDeadline,
            commitDeadline // not strictly after
        );
    }
}
