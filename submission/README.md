# Privacy-Preserving AI Bounty Judge — Submission

Refines the workshop's `AIJudge` so that **submissions stay hidden until judging
is complete**, closing the copy-a-rival's-answer flaw.

Two contracts, one per track:

| Track | Contract | How answers are hidden |
| --- | --- | --- |
| **Required** | [`hardhat/contracts/AIBountyJudge.sol`](../hardhat/contracts/AIBountyJudge.sol) | Commit-reveal: only a hash is public during submission. |
| **Advanced** | [`hardhat/contracts/RitualHiddenBountyJudge.sol`](../hardhat/contracts/RitualHiddenBountyJudge.sol) | Ciphertext on-chain; plaintext only ever decrypted **inside the TEE** at judge time. |

Tests: [`AIBountyJudge.t.sol`](../hardhat/contracts/AIBountyJudge.t.sol) (18 cases,
incl. fuzz) and [`RitualHiddenBountyJudge.t.sol`](../hardhat/contracts/RitualHiddenBountyJudge.t.sol)
(8 cases). **26 passing.**

```bash
cd hardhat
pnpm install
npx hardhat test solidity
```

> Build note: `hardhat.config.ts` enables `viaIR` + optimizer in the default
> profile. The Advanced contract assembles the full 30-field LLM precompile
> request on-chain; without IR codegen that overflows the EVM stack.

---

## Deployed & proven live on Ritual testnet

Both contracts are deployed on chain `1979` and the Required judge ran a full
cycle judged by the **real** TEE LLM executor (model `zai-org/GLM-4.7-FP8`). See
[`PROOF_OF_BUILDING.md`](./PROOF_OF_BUILDING.md) for all addresses, tx hashes, and
the model's on-chain verdict.

| Contract | Address |
| --- | --- |
| AIBountyJudge | `0xd5cf967071e8a85073723866a0dcecb056144e97` |
| RitualHiddenBountyJudge | `0x2e0fd754ab6adfb1845da2a5bdaa8cde024c0c9c` |

Scripts: `scripts/deploy.mjs` (deploy), `scripts/liveCycle.mjs` (live judge
cycle), `scripts/preflight.mjs` (executor + balance discovery).

---

## The flaw we fixed

In the original `AIJudge.sol`, `submitAnswer` wrote the **plaintext** answer to
storage immediately and `getSubmission` returned it to anyone. The deadline
check was even commented out (`// require(block.timestamp < bounty.deadline …)`).
Result: a latecomer reads every prior answer and submits an improved copy.

---

## Required track — commit-reveal lifecycle

```
createBounty(title, rubric, commitDeadline, revealDeadline)   payable, by owner
        │
        ▼  [ now < commitDeadline ]  COMMIT PHASE
submitCommitment(bountyId, commitment)         one per address
   commitment = keccak256(answer, salt, msg.sender, bountyId)   ← only the hash is public
        │
        ▼  [ commitDeadline ≤ now < revealDeadline ]  REVEAL PHASE
revealAnswer(bountyId, answer, salt)
   contract recomputes the hash and accepts only an exact match
        │
        ▼  [ now ≥ revealDeadline ]  JUDGE
judgeAll(bountyId, llmInput)                    owner only; revealed answers only
        │
        ▼
finalizeWinner(bountyId, winnerIndex)          pays a *revealed* winner
```

Design choices that go beyond the literal spec:

- **Commitment bound to `msg.sender` + `bountyId`.** Defeats the
  *commitment-copying* attack: an attacker who copies your hash can never reveal
  it (their address differs), so they cannot pass off your answer as theirs.
  Proven by `test_CommitmentCopyingAttackFails`.
- **Judging is gated on `revealDeadline`.** The owner cannot judge a partial set
  to exclude honest late revealers.
- **Finalize requires the winner to have revealed.** No paying a no-show.
- `getSubmission` returns an **empty** `answer` until the reveal lands — answers
  are never readable early (`test_AnswerStaysHiddenDuringCommitPhase`).

Computing a commitment off-chain (viem):

```ts
import { encodePacked, keccak256 } from "viem";

const commitment = keccak256(
  encodePacked(
    ["string", "bytes32", "address", "uint256"],
    [answer, salt, submitter, bountyId],
  ),
);
// salt must be a fresh 32-byte random value, kept secret until reveal.
```

The contract exposes the identical `computeCommitment(...)` `pure` function so
clients and tests can never drift from on-chain hashing.

---

## Advanced track — Ritual-native hidden submissions

```
createBounty(title, rubric, submitDeadline, executor)   executor = chosen TEE
        │
        ▼  [ now < submitDeadline ]
submitEncrypted(bountyId, ciphertext)          ciphertext = ECIES(answer → executor pubkey)
   stored on-chain as ciphertext + keccak256(ciphertext, sender, bountyId)
        │
        ▼  [ now ≥ submitDeadline ]
judgeAll(bountyId, params)                     ONE batch inference
   contract builds encryptedSecrets[] from storage and calls the LLM precompile;
   the TEE decrypts every answer inside the enclave and judges them together
        │
        ▼
finalizeWinner(bountyId, winnerIndex)
```

No commit-reveal round-trip and no plaintext window: the answer is decrypted
**only inside the enclave, at judge time**. See
[`ARCHITECTURE.md`](./ARCHITECTURE.md) for the full data-flow and the trust-gap
analysis (the Advanced track also closes a *second* flaw the Required track
cannot — an owner feeding the judge fabricated answers).

---

## Files

```
hardhat/contracts/AIBountyJudge.sol               Required: commit-reveal
hardhat/contracts/AIBountyJudge.t.sol             18 tests (incl. fuzz)
hardhat/contracts/RitualHiddenBountyJudge.sol     Advanced: TEE hidden submissions
hardhat/contracts/RitualHiddenBountyJudge.t.sol   8 tests
hardhat/ignition/modules/AIBountyJudge.ts         deploy module
hardhat/ignition/modules/RitualHiddenBountyJudge.ts
submission/ARCHITECTURE.md                        what's public/hidden, on/off-chain, batch
submission/TEST_PLAN.md                           reveal-case test plan
submission/REFLECTION.md                          reflection answer
```
