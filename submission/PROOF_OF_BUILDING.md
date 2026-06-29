# Proof of Building

**Fork:** https://github.com/tripppin163/ritual-chain-workshop
**Network:** Ritual testnet (chain id `1979`)
**Deployer:** `0x331496cB1860922E307666b9Efafad80a81e96a1`

## Deployed contracts

| Contract | Address | Deploy tx |
| --- | --- | --- |
| **AIBountyJudge** (Required — commit-reveal) | `0xd5cf967071e8a85073723866a0dcecb056144e97` | `0xcf4e020b9d38f8e1e5db97b0675643d8309f48cd682d2db2c963e7ed470e374d` |
| **RitualHiddenBountyJudge** (Advanced — TEE hidden submissions) | `0x2e0fd754ab6adfb1845da2a5bdaa8cde024c0c9c` | `0x233231b72afc59c0db4778d5f7be20f07c131f650820812e72d14458638bbcc2` |

Explorer: https://explorer.ritualfoundation.org/address/0xd5cf967071e8a85073723866a0dcecb056144e97

## Live end-to-end proof (real TEE judging)

A full commit-reveal cycle judged by the live LLM executor
`0xB42e435c4252A5a2E7440e37B609F00c61a0c91B` (model `zai-org/GLM-4.7-FP8`),
bounty id `1`:

| Step | Tx |
| --- | --- |
| createBounty | `0x700e8e2f01eb26c0c8c1bbc56ed35973c08018538a1f2e2e729df01613402782` |
| submitCommitment | `0x699faf4c3323d0cb53eea63a9ef67363bf682beee03abf3726fc4b25a6591c2d` |
| revealAnswer | `0x67b5ebbfa5d559c307ac4a6e6b98318bf1eaa82c1581f0ff0082dfb267db66d0` |
| **judgeAll (real TEE inference)** | `0xc1692780edb52464db0ef0f7a7ea41557367316738c647af977e656ce5b0b292` |
| finalizeWinner | `0x758c19a4e709efc44ee13f23d8de64c4bc5db4ccbb993f80c3f55eff9d62fddd` |

The model's verdict, decoded from the on-chain `completionData`, settled as:

```json
{"winnerIndex": 0, "summary": "The submission accurately explains the mechanism of hashing to obscure data and explicitly states the purpose is to prevent others from reading or copying the submission before the deadline."}
```

Final bounty state: `judged=true`, `finalized=true`, `winnerIndex=0`.

Reproduce: `node scripts/deploy.mjs` then `node scripts/liveCycle.mjs` (with
`DEPLOYER_PRIVATE_KEY` in `hardhat/.env`).

## What I built (short note)

Refined the workshop's `AIJudge` so submissions stay hidden until judging, on two
tracks:

- **Required — commit-reveal (`AIBountyJudge`).** Participants publish only
  `keccak256(answer, salt, msg.sender, bountyId)` during submission, then reveal
  after the deadline; only verified reveals are judged. Beyond the spec: the
  commitment is bound to `msg.sender`+`bountyId` (defeats commitment-copying —
  proven by a test), judging is gated on the reveal deadline, and a winner must
  have revealed to be paid.
- **Advanced — Ritual-native (`RitualHiddenBountyJudge`).** Answers are ECIES
  ciphertext on-chain and are only decrypted **inside the TEE** at judge time.
  The contract assembles the `encryptedSecrets[]` from storage and issues a
  single batch inference (one LLM call for all answers), which also closes a
  second flaw I found in the Required design: an owner could otherwise feed the
  judge fabricated answers via the owner-supplied `llmInput`.

26 passing Solidity tests (incl. fuzz + the commitment-copying attack). Full
write-up, architecture note, test plan, and reflection are in `submission/`.

A Ritual-specific gotcha worth flagging: `block.timestamp` is in **milliseconds**
on chain 1979, so deadlines are ms-based.
