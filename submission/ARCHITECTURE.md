# Architecture Note

## 1. What must be public, what must stay hidden

| Data | Visibility | Why |
| --- | --- | --- |
| Bounty title, rubric, reward, deadlines | **Public** | Participants must know the rules and the prize to play fairly. |
| Who submitted (address) + that they submitted | **Public** | Needed for accountability, anti-spam, and payout. |
| The answer text, *before* judging | **Hidden** | This is the whole point — visible answers get copied and improved. |
| The answer text, *after* judging | Public (Required) / optional (Advanced) | Once judging is locked, openness aids dispute resolution. |
| The AI verdict | **Public** | The result must be auditable by participants. |

Two ways to hide the answer until judging, with different trust assumptions.

## 2. Required track — commit-reveal

```
 participant            chain                         judge (owner)
 ───────────            ─────                         ─────────────
 pick answer, salt
 c = H(answer,salt,
       sender,bountyId)
        ──submitCommitment(c)──▶  store c                       (commit phase)
                                  answer NOT on chain
        ◀───────────────────────  only hashes are public
 (commitDeadline passes)
        ──revealAnswer(answer,salt)─▶ recompute H, must match c (reveal phase)
                                  store plaintext answer
 (revealDeadline passes)
                                  judgeAll(llmInput) ──▶ LLM precompile (0x0802)
                                  store verdict
                                  finalizeWinner(idx) ─▶ pay revealed winner
```

- **Where does plaintext exist?** On the participant's machine until reveal; then
  on-chain (and in the TEE during the single judging call). The point is that no
  plaintext is on-chain *during the submission window*.
- **On-chain:** commitment hash, then the revealed answer + salt. **Off-chain:**
  the answer + salt until the participant chooses to reveal.
- **Residual trust gap:** `judgeAll(bountyId, llmInput)` takes an
  **owner-supplied** `llmInput`. The owner *could* feed the model fabricated
  answers, drop a submission, or bias the prompt — the verdict is not bound on
  chain to the revealed set. The Required track cannot fix this cheaply
  (re-deriving and hashing the prompt on-chain is costly). This is the second,
  deeper flaw — addressed below.

## 3. Advanced track — Ritual-native (TEE) hidden submissions

```
 participant                         chain                          TEE executor (enclave)
 ───────────                         ─────                          ──────────────────────
 ct = ECIES(answer → executor pk)
        ──submitEncrypted(ct)──▶  store ct + H(ct,sender,bountyId)
                                  (answer is ciphertext only)
 (submitDeadline passes)
                  owner: judgeAll(params)
                  contract builds encryptedSecrets[] = stored ct's
                  llmInput = (executor, encryptedSecrets, messages
                             with {{ANSWER_i}}, …)        ──▶  decrypt each ct INSIDE enclave
                                                                substitute {{ANSWER_i}}
                                                                run ONE inference over all answers
                                  store verdict   ◀────────────  attested result
                  finalizeWinner(idx) ─▶ pay winner
```

- **Where does plaintext exist?** Only (a) on the participant's machine before
  encryption, and (b) inside the TEE enclave during judging. It never appears in
  chain state, in logs, or to the bounty owner / executor operator.
- **On-chain:** the ECIES ciphertext + a binding commitment
  `keccak256(ciphertext, sender, bountyId)`. Large answers store a DA pointer
  (HuggingFace / IPFS / GCS) as the ciphertext payload; small answers store the
  ciphertext inline.
- **Off-chain:** plaintext answer and the participant's keys.
- **How the LLM receives submissions for batch judging.** The contract collects
  every stored ciphertext into the precompile's `encryptedSecrets[]` field and
  issues **one** inference request. The prompt refers to each answer by a
  `{{ANSWER_i}}` placeholder; the TEE decrypts secret `ANSWER_i`, substitutes it,
  and judges all answers in a single forward pass — **not one LLM call per
  answer**. `test_FullLifecycleSingleBatchCall` asserts the precompile is hit
  exactly once via `vm.expectCall(..., 1)`.
- **Trust gap closed.** Because the **contract** — not the owner — builds
  `encryptedSecrets[]` straight from storage, the owner cannot substitute or omit
  answers. The only owner-controlled surface is `params.messages`, which can
  reference answers solely through `{{ANSWER_i}}` placeholders. The judged set is
  exactly the on-chain set.

### Why the seed matters (sealed-seed fairness)

`JudgeParams.seed` is forwarded to the precompile. For a bounty whose verdict
moves money, the seed should come from a source the owner does not control (a VRF
or commit-reveal beacon) so the owner cannot grind the model's sampling toward a
favored winner — Ritual's "sealed-seed" execution model. For deterministic,
auditable judging, low temperature + a fixed published seed makes the run
reproducible by any verifier.

## 4. ABI fidelity & assumptions

- The LLM request layout mirrors the workshop reference
  `web/src/lib/ritualLlm.ts`, whose own comment marks the precompile ABI as
  "best-effort, not yet pinned." The contract is structured so only
  `_buildLlmInput` changes if the official ABI shifts.
- `abi.encode(struct)` prefixes the dynamic tuple with one 32-byte offset word;
  `_stripLeadingOffset` removes it to match the flat `encodeAbiParameters(...)`
  output the precompile expects.
- One added convention: `encryptedSecrets[i]` is the secret named `ANSWER_i`,
  matched by the `{{ANSWER_i}}` placeholder. The exact secret-naming envelope
  follows Ritual's `SecretsACL` format.

## 5. What is decided by AI vs by a human

- **AI (inside the TEE):** reads the rubric + all answers and proposes a winner
  with a rationale. It is deliberately instructed that submissions are untrusted
  content and that it must judge only by the rubric (prompt-injection defense).
- **Human (the owner):** sets the rubric and deadlines, triggers judging, and
  calls `finalizeWinner` — the value-moving action stays a human decision that
  *can* follow the AI's recommendation but is not blindly bound to it. This keeps
  a human circuit-breaker over an AI that could be adversarially manipulated,
  while the AI does the impartial, scalable per-answer evaluation.
