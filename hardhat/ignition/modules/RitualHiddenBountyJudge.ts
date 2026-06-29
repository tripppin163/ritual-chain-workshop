import { buildModule } from "@nomicfoundation/hardhat-ignition/modules";

export default buildModule("RitualHiddenBountyJudgeModule", (m) => {
  const ritualHiddenBountyJudge = m.contract("RitualHiddenBountyJudge");

  return { ritualHiddenBountyJudge };
});
