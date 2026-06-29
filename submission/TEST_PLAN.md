# Test Plan

Run: `cd hardhat && npx hardhat test solidity` → **26 passing**.

The LLM precompile (`0x0802`) is mocked with `vm.mockCall` so judging logic is
testable in the EVM. Time is moved between phases with `vm.warp`; senders are set
with `vm.prank`. Revert reasons are matched exactly via
`abi.encodeWithSignature("Error(string)", …)`.

## Required track — reveal cases (`AIBountyJudge.t.sol`)

| # | Test | What it proves |
| --- | --- | --- |
| 1 | `test_FullLifecyclePaysWinner` | Happy path: commit→reveal→judge→finalize; winner receives the reward. |
| 2 | `test_AnswerStaysHiddenDuringCommitPhase` | **Invariant:** `getSubmission` returns an empty answer + `revealed=false` before reveal. |
| 3 | `test_RevertWhen_RevealWrongSalt` | Reveal with the wrong salt → `commitment mismatch`. |
| 4 | `test_RevertWhen_RevealWrongAnswer` | Reveal with a tampered answer → `commitment mismatch`. |
| 5 | `test_RevertWhen_RevealBeforeCommitDeadline` | Reveal too early → `reveal not started`. |
| 6 | `test_RevertWhen_RevealAfterRevealDeadline` | Reveal after the window → `reveal phase closed`. |
| 7 | `test_RevertWhen_DoubleReveal` | Revealing twice → `already revealed`. |
| 8 | `test_RevertWhen_RevealWithoutCommit` | Reveal with no prior commitment → `no commitment`. |
| 9 | `test_RevertWhen_CommitAfterDeadline` | Commit after the deadline → `commit phase closed`. |
| 10 | `test_RevertWhen_CommitTwice` | Second commitment from one address → `already committed`. |
| 11 | `test_RevertWhen_EmptyCommitment` | Zero commitment rejected → `empty commitment`. |
| 12 | `test_RevertWhen_JudgeBeforeRevealOver` | Judging during the reveal window → `reveal not over`. |
| 13 | `test_RevertWhen_NonOwnerJudges` | Only the bounty owner can judge → `not bounty owner`. |
| 14 | `test_RevertWhen_JudgeWithNoRevealedAnswers` | Judging with zero reveals → `no revealed answers`. |
| 15 | `test_RevertWhen_FinalizeNonRevealedWinner` | Cannot pay a winner who never revealed → `winner not revealed`. |
| 16 | `test_RevertWhen_RevealDeadlineBeforeCommit` | Bad deadlines at creation → `reveal must follow commit`. |
| 17 | `test_CommitmentCopyingAttackFails` | **Security:** copying a rival's commitment is unrevealable (bound to `msg.sender`). |
| 18 | `testFuzz_CommitRevealRoundtrip` | Fuzz (256 runs): any `answer`/`salt` commits and reveals to the same stored answer. |

## Advanced track (`RitualHiddenBountyJudge.t.sol`)

| # | Test | What it proves |
| --- | --- | --- |
| 1 | `test_FullLifecycleSingleBatchCall` | Happy path **and** the precompile is called **exactly once** (batch, not per-answer) via `vm.expectCall(…, 1)`. |
| 2 | `test_StoresCiphertextNotPlaintext` | Only ciphertext + a binding commitment are stored; there is no plaintext getter. |
| 3 | `test_RevertWhen_SubmitAfterDeadline` | Late submission → `submissions closed`. |
| 4 | `test_RevertWhen_SubmitTwice` | One submission per address → `already submitted`. |
| 5 | `test_RevertWhen_EmptyCiphertext` | Empty ciphertext rejected → `empty ciphertext`. |
| 6 | `test_RevertWhen_JudgeBeforeDeadline` | Judging while open → `still open`. |
| 7 | `test_RevertWhen_NonOwnerJudges` | Owner-only judging → `not bounty owner`. |
| 8 | `test_RevertWhen_JudgeNoSubmissions` | Judging an empty bounty → `no submissions`. |

## Manual / on-network checks (not in the EVM suite)

These require the live Ritual TEE and are out of scope for unit tests:

- The TEE actually decrypts `encryptedSecrets` and substitutes `{{ANSWER_i}}`.
- Attestation verification of the executor via `TEEServiceRegistry`.
- End-to-end gas + latency of `judgeAll` with the real precompile on chain 1979.
