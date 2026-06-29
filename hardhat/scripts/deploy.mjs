// Deploy AIBountyJudge (Required) + RitualHiddenBountyJudge (Advanced) to
// Ritual testnet. Reads the deployer key from env; never prints it.
import { readFileSync, writeFileSync } from "fs";
import { createPublicClient, createWalletClient, http, defineChain, formatEther } from "viem";
import { privateKeyToAccount } from "viem/accounts";

const ritual = defineChain({
  id: 1979,
  name: "Ritual",
  nativeCurrency: { name: "RITUAL", symbol: "RITUAL", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.ritualfoundation.org"] } },
});

const pk = process.env.DEPLOYER_PRIVATE_KEY;
if (!pk) { console.error("DEPLOYER_PRIVATE_KEY missing"); process.exit(1); }
const account = privateKeyToAccount(pk.startsWith("0x") ? pk : `0x${pk}`);

const publicClient = createPublicClient({ chain: ritual, transport: http() });
const walletClient = createWalletClient({ account, chain: ritual, transport: http() });

function artifact(name) {
  const p = `artifacts/contracts/${name}.sol/${name}.json`;
  const j = JSON.parse(readFileSync(p, "utf8"));
  return { abi: j.abi, bytecode: j.bytecode };
}

async function deploy(name) {
  const { abi, bytecode } = artifact(name);
  console.log(`\nDeploying ${name} …`);
  const hash = await walletClient.deployContract({ abi, bytecode, args: [] });
  console.log(`  deploy tx: ${hash}`);
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  console.log(`  address:   ${receipt.contractAddress}`);
  console.log(`  block:     ${receipt.blockNumber}  status: ${receipt.status}  gasUsed: ${receipt.gasUsed}`);
  return { name, address: receipt.contractAddress, deployTx: hash, block: Number(receipt.blockNumber) };
}

async function main() {
  console.log(`Deployer: ${account.address}`);
  console.log(`Native:   ${formatEther(await publicClient.getBalance({ address: account.address }))} RITUAL`);

  const out = {};
  out.AIBountyJudge = await deploy("AIBountyJudge");
  out.RitualHiddenBountyJudge = await deploy("RitualHiddenBountyJudge");

  writeFileSync("deployments.json", JSON.stringify(out, null, 2));
  console.log(`\n✅ Saved deployments.json`);
  console.log(JSON.stringify(out, null, 2));
}
main().catch((e) => { console.error("ERROR:", e.shortMessage || e.message); process.exit(1); });
