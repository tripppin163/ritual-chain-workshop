// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PrecompileConsumer} from "./utils/PrecompileConsumer.sol";

interface IRitualWallet {
    function deposit(uint256 lockDuration) external payable;

    function depositFor(address user, uint256 lockDuration) external payable;

    function withdraw(uint256 amount) external;

    function balanceOf(address) external view returns (uint256);

    function lockUntil(address) external view returns (uint256);
}

/// @title  AIBountyJudge — commit-reveal bounty with AI judging
/// @notice Hardened replacement for the original `AIJudge`. In the original,
///         `submitAnswer` stored the plaintext answer on-chain immediately, so
///         any participant could read a rival's answer via `getSubmission` and
///         submit an improved copy before the deadline. This version splits the
///         flow into two phases:
///
///           1. COMMIT  — participants publish only `keccak256(answer, salt,
///                        submitter, bountyId)`. The hash leaks nothing about
///                        the answer and is bound to the submitter + bounty.
///           2. REVEAL  — after the commit deadline, participants reveal their
///                        answer + salt. The contract recomputes the hash and
///                        only accepts a matching reveal. Only revealed answers
///                        are eligible for AI judging.
///
/// @dev    Binding the commitment to `msg.sender` and `bountyId` defeats the
///         "commitment-copying" attack: an attacker who copies someone else's
///         commitment hash can never produce a matching reveal (their address
///         differs), so they cannot claim a stolen answer as their own.
contract AIBountyJudge is PrecompileConsumer {
    uint256 public constant MAX_SUBMISSIONS = 10;
    uint256 public constant MAX_ANSWER_LENGTH = 2_000;

    uint256 public nextBountyId = 1;

    IRitualWallet wallet =
        IRitualWallet(0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948);

    struct Submission {
        address submitter;
        bytes32 commitment; // keccak256(answer, salt, submitter, bountyId)
        string answer; // empty string until revealed
        bool revealed;
    }

    struct Bounty {
        address owner;
        string title;
        string rubric;
        uint256 reward;
        uint256 commitDeadline; // commit phase: now < commitDeadline
        uint256 revealDeadline; // reveal phase: commitDeadline <= now < revealDeadline
        bool judged;
        bool finalized;
        bytes aiReview;
        uint256 winnerIndex;
        uint256 revealedCount;
        Submission[] submissions;
    }

    struct ConvoHistory {
        string storageType;
        string path;
        string secretsName;
    }

    /// @dev Flat view of a bounty (without the submissions array) returned by
    ///      `getBounty`. Returning a single struct instead of a 12-tuple keeps
    ///      the function under the EVM stack limit without needing viaIR.
    struct BountyView {
        address owner;
        string title;
        string rubric;
        uint256 reward;
        uint256 commitDeadline;
        uint256 revealDeadline;
        bool judged;
        bool finalized;
        uint256 submissionCount;
        uint256 revealedCount;
        uint256 winnerIndex;
        bytes aiReview;
    }

    mapping(uint256 => Bounty) public bounties;

    // bountyId => submitter => (submissionIndex + 1). 0 means "no commitment".
    mapping(uint256 => mapping(address => uint256)) private _slotOf;

    event BountyCreated(
        uint256 indexed bountyId,
        address indexed owner,
        string title,
        uint256 reward,
        uint256 commitDeadline,
        uint256 revealDeadline
    );

    event CommitmentSubmitted(
        uint256 indexed bountyId,
        uint256 indexed submissionIndex,
        address indexed submitter,
        bytes32 commitment
    );

    event AnswerRevealed(
        uint256 indexed bountyId,
        uint256 indexed submissionIndex,
        address indexed submitter
    );

    event AllAnswersJudged(uint256 indexed bountyId, bytes aiReview);

    event WinnerFinalized(
        uint256 indexed bountyId,
        uint256 indexed winnerIndex,
        address indexed winner,
        uint256 reward
    );

    modifier onlyOwner(uint256 bountyId) {
        require(msg.sender == bounties[bountyId].owner, "not bounty owner");
        _;
    }

    modifier bountyExists(uint256 bountyId) {
        require(bounties[bountyId].owner != address(0), "bounty not found");
        _;
    }

    // ------------------------------------------------------------------ //
    //                              Lifecycle                             //
    // ------------------------------------------------------------------ //

    function createBounty(
        string calldata title,
        string calldata rubric,
        uint256 commitDeadline,
        uint256 revealDeadline
    ) external payable returns (uint256 bountyId) {
        require(msg.value > 0, "reward required");
        require(commitDeadline > block.timestamp, "commit deadline in past");
        require(revealDeadline > commitDeadline, "reveal must follow commit");

        bountyId = nextBountyId++;

        Bounty storage bounty = bounties[bountyId];
        bounty.owner = msg.sender;
        bounty.title = title;
        bounty.rubric = rubric;
        bounty.reward = msg.value;
        bounty.commitDeadline = commitDeadline;
        bounty.revealDeadline = revealDeadline;
        bounty.winnerIndex = type(uint256).max;

        emit BountyCreated(
            bountyId,
            msg.sender,
            title,
            msg.value,
            commitDeadline,
            revealDeadline
        );
    }

    /// @notice Phase 1: publish only the commitment hash. One per address.
    function submitCommitment(
        uint256 bountyId,
        bytes32 commitment
    ) external bountyExists(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(block.timestamp < bounty.commitDeadline, "commit phase closed");
        require(commitment != bytes32(0), "empty commitment");
        require(_slotOf[bountyId][msg.sender] == 0, "already committed");
        require(
            bounty.submissions.length < MAX_SUBMISSIONS,
            "too many submissions"
        );

        bounty.submissions.push(
            Submission({
                submitter: msg.sender,
                commitment: commitment,
                answer: "",
                revealed: false
            })
        );

        // Store index+1 so that the default 0 unambiguously means "none".
        _slotOf[bountyId][msg.sender] = bounty.submissions.length;

        emit CommitmentSubmitted(
            bountyId,
            bounty.submissions.length - 1,
            msg.sender,
            commitment
        );
    }

    /// @notice Phase 2: reveal answer + salt. Verified against the commitment.
    function revealAnswer(
        uint256 bountyId,
        string calldata answer,
        bytes32 salt
    ) external bountyExists(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(block.timestamp >= bounty.commitDeadline, "reveal not started");
        require(block.timestamp < bounty.revealDeadline, "reveal phase closed");

        uint256 slot = _slotOf[bountyId][msg.sender];
        require(slot != 0, "no commitment");

        Submission storage submission = bounty.submissions[slot - 1];
        require(!submission.revealed, "already revealed");
        require(bytes(answer).length <= MAX_ANSWER_LENGTH, "answer too long");

        bytes32 expected = computeCommitment(
            answer,
            salt,
            msg.sender,
            bountyId
        );
        require(expected == submission.commitment, "commitment mismatch");

        submission.answer = answer;
        submission.revealed = true;
        bounty.revealedCount += 1;

        emit AnswerRevealed(bountyId, slot - 1, msg.sender);
    }

    /// @notice Canonical commitment derivation. Exposed so off-chain clients and
    ///         tests compute the exact same hash. Packed encoding is
    ///         unambiguous here: only `answer` is dynamic and it is first.
    function computeCommitment(
        string memory answer,
        bytes32 salt,
        address submitter,
        uint256 bountyId
    ) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(answer, salt, submitter, bountyId));
    }

    /// @notice Batch-judge all revealed answers via the Ritual LLM precompile.
    /// @dev    Judging is only allowed once the reveal phase is over, so the
    ///         owner cannot judge a partial set and exclude late revealers.
    ///         NOTE (documented trust gap): `llmInput` is owner-supplied, so the
    ///         Required track still trusts the owner to feed the real revealed
    ///         answers. The Advanced track (RitualHiddenBountyJudge) closes this
    ///         by having the TEE read on-chain ciphertext directly.
    function judgeAll(
        uint256 bountyId,
        bytes calldata llmInput
    ) external bountyExists(bountyId) onlyOwner(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(block.timestamp >= bounty.revealDeadline, "reveal not over");
        require(!bounty.judged, "already judged");
        require(!bounty.finalized, "already finalized");
        require(bounty.revealedCount > 0, "no revealed answers");

        bytes memory output = _executePrecompile(
            LLM_INFERENCE_PRECOMPILE,
            llmInput
        );

        (
            bool hasError,
            bytes memory completionData,
            ,
            string memory errorMessage,

        ) = abi.decode(output, (bool, bytes, bytes, string, ConvoHistory));

        require(!hasError, errorMessage);

        bounty.judged = true;
        bounty.aiReview = completionData;

        emit AllAnswersJudged(bountyId, completionData);
    }

    function finalizeWinner(
        uint256 bountyId,
        uint256 winnerIndex
    ) external bountyExists(bountyId) onlyOwner(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(bounty.judged, "not judged yet");
        require(!bounty.finalized, "already finalized");
        require(winnerIndex < bounty.submissions.length, "invalid winner");

        Submission storage winning = bounty.submissions[winnerIndex];
        require(winning.revealed, "winner not revealed");

        bounty.finalized = true;
        bounty.winnerIndex = winnerIndex;

        address winner = winning.submitter;
        uint256 reward = bounty.reward;
        bounty.reward = 0;

        (bool ok, ) = payable(winner).call{value: reward}("");
        require(ok, "payment failed");

        emit WinnerFinalized(bountyId, winnerIndex, winner, reward);
    }

    // ------------------------------------------------------------------ //
    //                                Views                               //
    // ------------------------------------------------------------------ //

    function getBounty(
        uint256 bountyId
    ) external view bountyExists(bountyId) returns (BountyView memory) {
        Bounty storage bounty = bounties[bountyId];
        return
            BountyView({
                owner: bounty.owner,
                title: bounty.title,
                rubric: bounty.rubric,
                reward: bounty.reward,
                commitDeadline: bounty.commitDeadline,
                revealDeadline: bounty.revealDeadline,
                judged: bounty.judged,
                finalized: bounty.finalized,
                submissionCount: bounty.submissions.length,
                revealedCount: bounty.revealedCount,
                winnerIndex: bounty.winnerIndex,
                aiReview: bounty.aiReview
            });
    }

    /// @notice Returns the commitment always, but the plaintext `answer` only
    ///         after it has been revealed. During the commit phase `answer` is
    ///         the empty string — answers are never readable early.
    function getSubmission(
        uint256 bountyId,
        uint256 index
    )
        external
        view
        bountyExists(bountyId)
        returns (
            address submitter,
            bytes32 commitment,
            string memory answer,
            bool revealed
        )
    {
        Bounty storage bounty = bounties[bountyId];
        require(index < bounty.submissions.length, "invalid index");

        Submission storage submission = bounty.submissions[index];
        return (
            submission.submitter,
            submission.commitment,
            submission.answer,
            submission.revealed
        );
    }
}
