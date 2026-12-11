import type {AccountRole} from "@/lib/site";
export const integrationRoles: AccountRole[] = ["administrator"];
export const canOperateIntegration=(role:AccountRole)=>integrationRoles.includes(role);
export const peerNames={
  "hq-v3-classroom": "Headquarters"
} as const;
