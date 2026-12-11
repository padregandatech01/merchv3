import { site, type AccountRole } from "@/lib/site";
export const origin = "https://merchv3.vercel.app";
export const managerRole: AccountRole = "administrator";
export const issuableRoles: AccountRole[] = ["buyer","wholesale_supplier","commission_supplier"];
export const selfRoles: AccountRole[] = ["buyer"];
export const canManage = (role: AccountRole) => role === managerRole;
export const recoveryCookie = "loxada-" + site.slug + "-recovery";
