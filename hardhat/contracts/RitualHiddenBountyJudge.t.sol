// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {RitualHiddenBountyJudge} from "./RitualHiddenBountyJudge.sol";

/// @title Tests for the Advanced (Ritual-native) hidden-submission judge.
/// @notice Verifies that answers are stored only as ciphertext, that judging is
///         a single batch call, and the usual access-control / lifecycle rules.
contract RitualHiddenBountyJudgeTest is Test {
    RitualHiddenBountyJudge internal judge;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal executor = makeAddr("tee-executor");

    uint256 internal constant REWARD = 1 ether;
    uint256 internal submitDeadline;

    struct Convo {
        string storageType;
        string path;
        string secretsName;
    }

    function setUp() public {
        judge = new RitualHiddenBountyJudge();
        vm.warp(1_000_000);
        submitDeadline = block.timestamp + 1 hours;
        vm.deal(owner, 100 ether);
    }

    // ----------------------------- helpers ----------------------------- //

    function _createBounty() internal returns (uint256 id) {
        vm.prank(owner);
        id = judge.createBounty{value: REWARD}(
            "Best design",
            "Judge by clarity and correctness.",
            submitDeadline,
            executor
        );
    }

    function _submit(uint256 id, address who, bytes memory ct) internal {
        vm.prank(who);
        judge.submitEncrypted(id, ct);
    }

    function _params() internal pure returns (RitualHiddenBountyJudge.JudgeParams memory) {
        return
            RitualHiddenBountyJudge.JudgeParams({
                messages: '[{"role":"user","content":"judge {{ANSWER_0}} {{ANSWER_1}}"}]',
                model: "zai-org/GLM-4.7-FP8",
                userPublicKey: bytes(""),
                secretSignatures: new bytes[](0),
                seed: int256(-1),
                temperature: int256(100),
                maxCompletionTokens: int256(1024)
            });
    }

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
        vm.mockCall(address(0x0802), "", abi.encode(bytes(""), actualOutput));
    }

    function _err(string memory m) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", m);
    }

    // --------------------------- happy path ---------------------------- //

    function test_FullLifecycleSingleBatchCall() public {
        uint256 id = _createBounty();
        _submit(id, alice, hex"aa11");
        _submit(id, bob, hex"bb22");

        vm.warp(submitDeadline);
        _mockJudge(0);

        // The LLM precompile must be hit exactly once — batch, not per-answer.
        vm.expectCall(address(0x0802), bytes(""), 1);
        vm.prank(owner);
        judge.judgeAll(id, _params());

        uint256 balBefore = alice.balance;
        vm.prank(owner);
        judge.finalizeWinner(id, 0);
        assertEq(alice.balance, balBefore + REWARD);
    }

    // ------------------- the core privacy invariant -------------------- //

    function test_StoresCiphertextNotPlaintext() public {
        uint256 id = _createBounty();
        bytes memory ct = hex"deadbeefcafe";
        _submit(id, alice, ct);

        (address submitter, bytes memory ciphertext, bytes32 commitment) = judge
            .getEncryptedSubmission(id, 0);

        assertEq(submitter, alice);
        assertEq(ciphertext, ct);
        assertEq(
            commitment,
            keccak256(abi.encodePacked(ct, alice, id)),
            "commitment binds ciphertext to submitter + bounty"
        );
        // There is deliberately no function that returns a plaintext answer.
    }

    // --------------------------- submit cases -------------------------- //

    function test_RevertWhen_SubmitAfterDeadline() public {
        uint256 id = _createBounty();
        vm.warp(submitDeadline);
        vm.prank(alice);
        vm.expectRevert(_err("submissions closed"));
        judge.submitEncrypted(id, hex"aa");
    }

    function test_RevertWhen_SubmitTwice() public {
        uint256 id = _createBounty();
        _submit(id, alice, hex"aa");
        vm.prank(alice);
        vm.expectRevert(_err("already submitted"));
        judge.submitEncrypted(id, hex"bb");
    }

    function test_RevertWhen_EmptyCiphertext() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        vm.expectRevert(_err("empty ciphertext"));
        judge.submitEncrypted(id, hex"");
    }

    // ---------------------------- judge cases -------------------------- //

    function test_RevertWhen_JudgeBeforeDeadline() public {
        uint256 id = _createBounty();
        _submit(id, alice, hex"aa");
        _mockJudge(0);
        vm.prank(owner);
        vm.expectRevert(_err("still open"));
        judge.judgeAll(id, _params());
    }

    function test_RevertWhen_NonOwnerJudges() public {
        uint256 id = _createBounty();
        _submit(id, alice, hex"aa");
        vm.warp(submitDeadline);
        _mockJudge(0);
        vm.prank(alice);
        vm.expectRevert(_err("not bounty owner"));
        judge.judgeAll(id, _params());
    }

    function test_RevertWhen_JudgeNoSubmissions() public {
        uint256 id = _createBounty();
        vm.warp(submitDeadline);
        _mockJudge(0);
        vm.prank(owner);
        vm.expectRevert(_err("no submissions"));
        judge.judgeAll(id, _params());
    }
}
