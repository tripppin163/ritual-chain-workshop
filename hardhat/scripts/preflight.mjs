// Read-only preflight. Derives ONLY the public address from the key in env,
// reports native + RitualWallet balances, lists live LLM TEE executors, and
// checks the faucet. Never prints the private key.
import { createPublicClient, http, defineChain, formatEther } from "viem";
import { privateKeyToAccount } from "viem/accounts";

const ritual = defineChain({
  id: 1979,
  name: "Ritual",
  nativeCurrency: { name: "RITUAL", symbol: "RITUAL", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.ritualfoundation.org"] } },
});
const client = createPublicClient({ chain: ritual, transport: http() });

const RITUAL_WALLET = "0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948";
const TEE_SERVICE_REGISTRY = "0x9644e8562cE0Fe12b4deeC4163c064A8862Bf47F";
const CAP_LLM = 1;

const walletAbi = [
  { name: "balanceOf", type: "function", stateMutability: "view", inputs: [{ name: "u", type: "address" }], outputs: [{ type: "uint256" }] },
  { name: "lockUntil", type: "function", stateMutability: "view", inputs: [{ name: "u", type: "address" }], outputs: [{ type: "uint256" }] },
];
const registryAbi = [
  {
    inputs: [{ name: "capability", type: "uint8" }, { name: "checkValidity", type: "bool" }],
    name: "getServicesByCapability",
    outputs: [{
      type: "tuple[]",
      components: [
        { name: "node", type: "tuple", components: [
          { name: "paymentAddress", type: "address" },
          { name: "teeAddress", type: "address" },
          { name: "teeType", type: "uint8" },
          { name: "publicKey", type: "bytes" },
          { name: "endpoint", type: "string" },
          { name: "certPubKeyHash", type: "bytes32" },
          { name: "capability", type: "uint8" },
        ]},
        { name: "isValid", type: "bool" },
        { name: "workloadId", type: "bytes32" },
      ],
    }],
    stateMutability: "view",
    type: "function",
  },
];

const pk = process.env.DEPLOYER_PRIVATE_KEY;
if (!pk) { console.error("DEPLOYER_PRIVATE_KEY not in env"); process.exit(1); }
const account = privateKeyToAccount(pk.startsWith("0x") ? pk : `0x${pk}`);

async function main() {
  const block = await client.getBlockNumber();
  console.log(`✅ Chain reachable. Block: ${block}`);
  console.log(`Deployer address: ${account.address}`);

  const native = await client.getBalance({ address: account.address });
  console.log(`Native balance:   ${formatEther(native)} RITUAL`);

  const [wbal, lock] = await Promise.all([
    client.readContract({ address: RITUAL_WALLET, abi: walletAbi, functionName: "balanceOf", args: [account.address] }),
    client.readContract({ address: RITUAL_WALLET, abi: walletAbi, functionName: "lockUntil", args: [account.address] }),
  ]);
  console.log(`RitualWallet bal: ${formatEther(wbal)} RITUAL (lockUntil block ${lock})`);

  const services = await client.readContract({
    address: TEE_SERVICE_REGISTRY, abi: registryAbi,
    functionName: "getServicesByCapability", args: [CAP_LLM, true],
  });
  const valid = services.filter((s) => s.isValid);
  console.log(`\nLLM executors: ${services.length} total, ${valid.length} valid`);
  for (const s of services) {
    console.log(`  - ${s.node.teeAddress}  valid=${s.isValid}  pkBytes=${(s.node.publicKey.length - 2) / 2}`);
  }
  if (valid[0]) console.log(`\n👉 EXECUTOR=${valid[0].node.teeAddress}`);

  try {
    const r = await fetch("https://faucet.ritualfoundation.org/api/info");
    console.log(`\nFaucet /api/info (${r.status}): ${(await r.text()).slice(0, 300)}`);
  } catch (e) { console.log(`Faucet info failed: ${e.message}`); }
}
main().catch((e) => { console.error("ERROR:", e.shortMessage || e.message); process.exit(1); });
