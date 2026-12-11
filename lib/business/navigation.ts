export function businessNavigation(role:string):Record<string,string>{
 if(role==="administrator")return {queue:"Work Queue",products:"Products",rights:"Product rights",catalog:"Inventory",relationships:"Suppliers",requests:"Supply requests",quotes:"Quotations",supply:"Receiving",quarantine:"Quarantined goods",settlement:"Supplier settlement",orders:"Orders",cases:"Customer support",finance:"Financial remedies",summary:"Analytics",settings:"Checkout settings"};
 if(role==="buyer")return {catalog:"Shop",checkout:"Cart",orders:"Orders",cases:"Support"};
 return {supply:"Orders",requests:"Requests",quotes:"Quotations",settlement:"Settlement",summary:"Performance"};
}
export function businessDefault(role:string){return role==="administrator"?"queue":role==="buyer"?"catalog":"supply";}
export function businessSection(role:string,requested:unknown){return typeof requested==="string"&&Object.hasOwn(businessNavigation(role),requested)?requested:businessDefault(role);}

/** Primary workspaces are business responsibilities; child routes preserve contextual tasks and deep links. */
export function businessPrimaryNavigation(role:string):Record<string,string>{
 if(role!=="administrator")return businessNavigation(role);
 return {queue:"Work Queue",products:"Products",relationships:"Suppliers",catalog:"Inventory",orders:"Orders",accounts:"Accounts",summary:"Analytics"};
}
export function businessGroup(role:string,section:string):string{
 if(role!=="administrator")return section;
 if(section==="rights")return "products";
 if(["requests","quotes","settlement"].includes(section))return "relationships";
 if(["supply","quarantine"].includes(section))return "catalog";
 if(["cases","finance","settings"].includes(section))return "orders";
 return section;
}
export function businessContextNavigation(role:string,section:string):Record<string,string>{
 if(role!=="administrator")return {};
 const group=businessGroup(role,section);
 if(group==="products")return {products:"Product records",rights:"Rights"};
 if(group==="relationships")return {relationships:"Relationships",requests:"Supply requests",quotes:"Quotations",settlement:"Settlement"};
 if(group==="catalog")return {catalog:"Stock",supply:"Receiving",quarantine:"Quarantined goods"};
 if(group==="orders")return {orders:"Orders",cases:"Support cases",finance:"Financial remedies",settings:"Checkout settings"};
 return {};
}
