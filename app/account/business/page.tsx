import Link from "next/link";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {createClient} from "@/lib/supabase/server";
import Business from "@/app/components/business-workspace";
export const dynamic="force-dynamic";
type Row={id:string;name:string;[key:string]:unknown};
export default async function BusinessPage({searchParams}:{searchParams:Promise<{section?:string}>}){
 const account=await getCurrentAccount();if(!account)redirect("/");
 const admin=account.role==="administrator",buyer=account.role==="buyer";
 const sections=admin?{catalog:"Products & inventory",quotes:"Procurement",supply:"Receiving",orders:"Orders",settings:"Checkout settings"}:buyer?{catalog:"Shop",checkout:"Checkout",orders:"My orders"}:{catalog:"Products",quotes:"Quotations",supply:"Supply orders"};
 const requested=(await searchParams).section??"catalog";
 const section=Object.hasOwn(sections,requested)?requested:"catalog";
 const client=await createClient(true);
 const [result,products,checkout]=await Promise.all([["settings","checkout"].includes(section)?Promise.resolve({data:[],error:null}):client.rpc("merch_workspace",{p_section:section}),section==="quotes"&&!admin?client.rpc("merch_workspace",{p_section:"catalog"}):Promise.resolve({data:[],error:null}),admin||buyer?client.rpc("merch_checkout_view"):Promise.resolve({data:{},error:null})]);
 return <main className="account-frame space-y-4"><header className="flex flex-wrap items-center justify-between gap-3"><div><p className="brand-mark">Loxada · Merchandise</p><h1 className="text-2xl font-semibold">{sections[section as keyof typeof sections]}</h1></div><Link className="secondary-button" href="/account">Account</Link></header>
 <nav aria-label="Business operations" className="flex flex-wrap gap-2">{Object.entries(sections).map(([id,label])=><Link key={id} href={"/account/business?section="+id} aria-current={section===id?"page":undefined} className={section===id?"primary-button":"secondary-button"}>{label}</Link>)}</nav>
 {result.error||products.error||checkout.error?<p role="alert" className="management-card">Unable to load records. <Link href={"/account/business?section="+section} className="underline">Try again</Link></p>:<Business key={section} role={account.role} section={section} rows={result.data as Row[]} catalog={products.data as Row[]} checkout={checkout.data??{}}/>}
 </main>
}
