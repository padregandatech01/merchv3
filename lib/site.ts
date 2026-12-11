export const site = {
  "slug": "merchandise",
  "name": "Merchandise",
  "projectRef": "qmweyqzscopogtfkuxql",
  "accent": "#176449",
  "background": "#edf6f0",
  "roles": {
    "administrator": "Department Administrator",
    "buyer": "Buyer",
    "wholesale_supplier": "Wholesale Supplier",
    "commission_supplier": "Commission Supplier"
  }
} as const;
export type AccountRole = keyof typeof site.roles;
export function isRole(value: unknown): value is AccountRole {
  return typeof value === "string" && Object.hasOwn(site.roles, value);
}
