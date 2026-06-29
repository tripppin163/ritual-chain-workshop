// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PrecompileConsumer} from "./utils/PrecompileConsumer.sol";

interface IRitualWallet {
    function balanceOf(address) external view returns (uint256);
}

/// @title  RitualHiddenBountyJudge — Advanced track (Ritual-native)
/// @notice Submissions are encrypted to the TEE executor and stay ciphertext
///         on-chain right up to the AI judging step. No commit-reveal dance and
///         no plaintext window: the answer is only ever decrypted *inside* the
///         enclave, at judge time, as an injected private input.
///
/// @dev    Where does plaintext exist?
///           - On the participant's machine, before encryption.
///           - Inside the TEE enclave, during `judgeAll`, after the executor
///             decrypts the injected secrets. It never leaves the enclave.
///         What is stored on-chain vs off-chain?
///           - On-chain: the ECIES ciphertext of each answer + a binding
///             commitment (keccak256(ciphertext, submitter, bountyId)). Small
///             answers can live fully on-chain; large ones store a DA pointer
///             (HuggingFace/IPFS/GCS) as the ciphertext payload instead.
///           - Off-chain: the plaintext answer and the participant's salt/keys.
///         How does the LLM receive submissions for batch judging?
///           - `judgeAll` collects every stored ciphertext into the precompile's
///             `encryptedSecrets[]` field and sends ONE inference request whose
///             prompt references each answer by a `{{ANSWER_i}}` placeholder.
///             The TEE decrypts the secrets, substitutes them, and judges all
///             answers in a single call — not one LLM call per answer.
///
///         Trust-gap note: because the contract — not the owner — builds the
///         `encryptedSecrets[]` array straight from storage, the owner cannot
///         feed the judge fabricated or omitted answers. This closes the gap
///         left open by the Required-track `judgeAll(bountyId, llmInput)`.
///
///         ABI fidelity: the LLM request layout mirrors the workshop's
///         `web/src/lib/ritualLlm.ts` reference (the precompile ABI is marked
///         "best-effort, not yet pinned" there). The one convention we add is
///         that `encryptedSecrets[i]` is the secret named `ANSWER_i`, matched by
///         the `{{ANSWER_i}}` placeholder in the prompt.
contract RitualHiddenBountyJudge is PrecompileConsumer {
    uint256 public constant MAX_SUBMISSIONS = 10;
    uint256 public constant MAX_CIPHERTEXT_LENGTH = 8_000;
    uint256 public constant LLM_TTL_BLOCKS = 300;

    uint256 public nextBountyId = 1;

    IRitualWallet wallet =
        IRitualWallet(0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948);

    struct EncSubmission {
        address submitter;
        bytes ciphertext; // ECIES(answer) -> executor's TEE pubkey, or DA ref
        bytes32 commitment; // keccak256(ciphertext, submitter, bountyId)
    }

    struct Bounty {
        address owner;
        string title;
        string rubric;
        uint256 reward;
        uint256 submitDeadline;
        address executor; // TEE executor the answers are encrypted to
        bool judged;
        bool finalized;
        bytes aiReview;
        uint256 winnerIndex;
        EncSubmission[] submissions;
    }

    struct ConvoHistory {
        string storageType;
        string path;
        string secretsName;
    }

    /// @dev Full LLM precompile request. Field order mirrors the flat parameter
    ///      list in `web/src/lib/ritualLlm.ts`. We populate it in memory (no
    ///      stack pressure) and ABI-encode it in one shot — see `_buildLlmInput`.
    struct LlmRequest {
        address executor;
        bytes[] encryptedSecrets;
        uint256 ttl;
        bytes[] secretSignatures;
        bytes userPublicKey;
        string messages;
        string model;
        int256 frequencyPenalty;
        string logitBiasJson;
        bool logprobs;
        int256 maxCompletionTokens;
        string metadataJson;
        string modalitiesJson;
        uint256 n;
        bool parallelToolCalls;
        int256 presencePenalty;
        string reasoningEffort;
        bytes responseFormatData;
        int256 seed;
        string serviceTier;
        string stopJson;
        bool stream;
        int256 temperature;
        bytes toolChoiceData;
        bytes toolsData;
        int256 topLogprobs;
        int256 topP;
        string user;
        bool piiEnabled;
        ConvoHistory convoHistory;
    }

    /// @notice Owner-tunable parts of the judging request. Everything that
    ///         affects *which answers* are judged is taken from storage, not
    ///         from here.
    struct JudgeParams {
        string messages; // JSON chat messages with {{ANSWER_i}} placeholders
        string model; // e.g. "zai-org/GLM-4.7-FP8"
        bytes userPublicKey; // optional: encrypt the verdict back to the owner
        bytes[] secretSignatures; // authorize TEE decryption of each secret
        int256 seed; // -1 = executor/protocol-chosen; set for reproducible runs
        int256 temperature; // fixed-point per ritualLlm.ts; low = stable judging
        int256 maxCompletionTokens;
    }

    mapping(uint256 => Bounty) public bounties;
    mapping(uint256 => mapping(address => uint256)) private _slotOf;

    event BountyCreated(
        uint256 indexed bountyId,
        address indexed owner,
        address indexed executor,
        uint256 reward,
        uint256 submitDeadline
    );
    event EncryptedSubmission(
        uint256 indexed bountyId,
        uint256 indexed submissionIndex,
        address indexed submitter,
        bytes32 commitment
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
        uint256 submitDeadline,
        address executor
    ) external payable returns (uint256 bountyId) {
        require(msg.value > 0, "reward required");
        require(submitDeadline > block.timestamp, "deadline in past");
        require(executor != address(0), "executor required");

        bountyId = nextBountyId++;
        Bounty storage bounty = bounties[bountyId];
        bounty.owner = msg.sender;
        bounty.title = title;
        bounty.rubric = rubric;
        bounty.reward = msg.value;
        bounty.submitDeadline = submitDeadline;
        bounty.executor = executor;
        bounty.winnerIndex = type(uint256).max;

        emit BountyCreated(
            bountyId,
            msg.sender,
            executor,
            msg.value,
            submitDeadline
        );
    }

    /// @notice Submit an answer that is already ECIES-encrypted to the bounty's
    ///         TEE executor. The plaintext never touches the chain.
    function submitEncrypted(
        uint256 bountyId,
        bytes calldata ciphertext
    ) external bountyExists(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(block.timestamp < bounty.submitDeadline, "submissions closed");
        require(!bounty.judged, "already judged");
        require(ciphertext.length > 0, "empty ciphertext");
        require(ciphertext.length <= MAX_CIPHERTEXT_LENGTH, "ciphertext too big");
        require(_slotOf[bountyId][msg.sender] == 0, "already submitted");
        require(
            bounty.submissions.length < MAX_SUBMISSIONS,
            "too many submissions"
        );

        bytes32 commitment = keccak256(
            abi.encodePacked(ciphertext, msg.sender, bountyId)
        );

        bounty.submissions.push(
            EncSubmission({
                submitter: msg.sender,
                ciphertext: ciphertext,
                commitment: commitment
            })
        );
        _slotOf[bountyId][msg.sender] = bounty.submissions.length;

        emit EncryptedSubmission(
            bountyId,
            bounty.submissions.length - 1,
            msg.sender,
            commitment
        );
    }

    /// @notice Batch-judge every encrypted answer in one TEE inference call.
    /// @dev    The contract assembles `encryptedSecrets[]` from storage, so the
    ///         owner cannot substitute answers. `params.messages` is the only
    ///         owner-controlled surface and may reference answers solely through
    ///         `{{ANSWER_i}}` placeholders.
    function judgeAll(
        uint256 bountyId,
        JudgeParams calldata params
    ) external bountyExists(bountyId) onlyOwner(bountyId) {
        Bounty storage bounty = bounties[bountyId];

        require(block.timestamp >= bounty.submitDeadline, "still open");
        require(!bounty.judged, "already judged");
        require(!bounty.finalized, "already finalized");

        uint256 count = bounty.submissions.length;
        require(count > 0, "no submissions");

        bytes memory llmInput = _buildLlmInput(bountyId, params);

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

        bounty.finalized = true;
        bounty.winnerIndex = winnerIndex;

        address winner = bounty.submissions[winnerIndex].submitter;
        uint256 reward = bounty.reward;
        bounty.reward = 0;

        (bool ok, ) = payable(winner).call{value: reward}("");
        require(ok, "payment failed");

        emit WinnerFinalized(bountyId, winnerIndex, winner, reward);
    }

    // ------------------------------------------------------------------ //
    //                       LLM request assembly                         //
    // ------------------------------------------------------------------ //

    /// @dev Collects the stored ciphertexts into the precompile's
    ///      `encryptedSecrets[]` and ABI-encodes the full request. Layout
    ///      mirrors the flat parameter list in `web/src/lib/ritualLlm.ts`.
    function _buildLlmInput(
        uint256 bountyId,
        JudgeParams calldata params
    ) internal view returns (bytes memory) {
        Bounty storage bounty = bounties[bountyId];

        uint256 count = bounty.submissions.length;
        bytes[] memory secrets = new bytes[](count);
        for (uint256 i = 0; i < count; i++) {
            // Secret i is named ANSWER_i (see contract-level ABI note) and
            // carries the on-chain ciphertext verbatim. Sourced from storage,
            // so the owner cannot substitute or omit answers.
            secrets[i] = bounty.submissions[i].ciphertext;
        }

        LlmRequest memory req;
        req.executor = bounty.executor;
        req.encryptedSecrets = secrets;
        req.ttl = LLM_TTL_BLOCKS;
        req.secretSignatures = params.secretSignatures;
        req.userPublicKey = params.userPublicKey;
        req.messages = params.messages;
        req.model = params.model;
        req.maxCompletionTokens = params.maxCompletionTokens;
        req.n = 1;
        req.reasoningEffort = "low";
        req.seed = params.seed;
        req.temperature = params.temperature;
        req.topLogprobs = -1;
        req.topP = 1000;
        req.convoHistory = ConvoHistory("", "", "");
        // All other fields default to 0 / "" / false, matching ritualLlm.ts.

        // `abi.encode(struct)` prefixes the (dynamic) tuple with a single 32-byte
        // offset word. Stripping it yields exactly the flat encoding that
        // `encodeAbiParameters(...)` produces off-chain.
        return _stripLeadingOffset(abi.encode(req));
    }

    /// @dev Drops the leading 32-byte ABI offset word. ABI encodings are
    ///      32-byte aligned, so the remaining length is always a multiple of 32.
    function _stripLeadingOffset(
        bytes memory enc
    ) internal pure returns (bytes memory out) {
        uint256 len = enc.length - 32;
        out = new bytes(len);
        assembly ("memory-safe") {
            let src := add(enc, 64) // skip length word + offset word
            let dst := add(out, 32)
            for {
                let i := 0
            } lt(i, len) {
                i := add(i, 32)
            } {
                mstore(add(dst, i), mload(add(src, i)))
            }
        }
    }

    // ------------------------------------------------------------------ //
    //                                Views                               //
    // ------------------------------------------------------------------ //

    function getBounty(
        uint256 bountyId
    )
        external
        view
        bountyExists(bountyId)
        returns (
            address owner,
            string memory title,
            string memory rubric,
            uint256 reward,
            uint256 submitDeadline,
            address executor,
            bool judged,
            bool finalized,
            uint256 submissionCount,
            uint256 winnerIndex,
            bytes memory aiReview
        )
    {
        Bounty storage bounty = bounties[bountyId];
        return (
            bounty.owner,
            bounty.title,
            bounty.rubric,
            bounty.reward,
            bounty.submitDeadline,
            bounty.executor,
            bounty.judged,
            bounty.finalized,
            bounty.submissions.length,
            bounty.winnerIndex,
            bounty.aiReview
        );
    }

    /// @notice Returns the ciphertext + commitment. There is no plaintext getter
    ///         by construction — the plaintext only ever exists inside the TEE.
    function getEncryptedSubmission(
        uint256 bountyId,
        uint256 index
    )
        external
        view
        bountyExists(bountyId)
        returns (address submitter, bytes memory ciphertext, bytes32 commitment)
    {
        Bounty storage bounty = bounties[bountyId];
        require(index < bounty.submissions.length, "invalid index");
        EncSubmission storage s = bounty.submissions[index];
        return (s.submitter, s.ciphertext, s.commitment);
    }
}
