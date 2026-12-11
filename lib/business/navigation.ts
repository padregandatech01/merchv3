export function businessNavigation(role:string):Record<string,string>{
 if(role==="administrator")return {queue:"Work Queue",products:"Products",rights:"Product rights",catalog:"Inventory",relationships:"Suppliers",requests:"Supply requests",quotes:"Quotations",supply:"Receiving",settlement:"Supplier settlement",orders:"Orders",cases:"Customer support",finance:"Financial remedies",summary:"Analytics",settings:"Checkout settings"};
 if(role==="buyer")return {catalog:"Shop",checkout:"Cart",orders:"Orders",cases:"Support"};
 return {supply:"Orders",requests:"Requests",quotes:"Quotations",settlement:"Settlement",summary:"Performance"};
}
export function businessDefault(role:string){return role==="administrator"?"queue":role==="buyer"?"catalog":"supply";}
export function businessSection(role:string,requested:unknown){return typeof requested==="string"&&Object.hasOwn(businessNavigation(role),requested)?requested:businessDefault(role);}
