import { buildModule } from "@nomicfoundation/hardhat-ignition/modules";

export default buildModule("AIBountyJudgeModule", (m) => {
  const aiBountyJudge = m.contract("AIBountyJudge");

  return { aiBountyJudge };
});
