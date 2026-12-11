import Link from "next/link";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {createClient} from "@/lib/supabase/server";
import Business from "@/app/components/business-workspace";
export const dynamic="force-dynamic";
type Row={id:string;name:string;[key:string]:unknown};
export default async function BusinessPage({searchParams}:{searchParams:Promise<{section?:string;start?:string;end?:string}>}){
 const account=await getCurrentAccount();if(!account)redirect("/");
 const admin=account.role==="administrator",buyer=account.role==="buyer";
 const sections=admin?{catalog:"Products & inventory",quotes:"Procurement",supply:"Receiving",orders:"Orders",cases:"Customer support",summary:"Performance",settings:"Checkout settings"}:buyer?{catalog:"Shop",checkout:"Cart",orders:"My orders",cases:"Support"}:{supply:"Orders",quotes:"Quotations",catalog:"Products",summary:"Performance"};
 const params=await searchParams;const requested=params.section??(admin?"orders":buyer?"catalog":"supply");
 const today=new Intl.DateTimeFormat("en-CA",{timeZone:"Asia/Manila",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const valid=(v:unknown):v is string=>typeof v==="string"&&/^\d{4}-\d{2}-\d{2}$/.test(v);
 const period={start:valid(params.start)?params.start:today.slice(0,7)+"-01",end:valid(params.end)?params.end:today};
 const section=Object.hasOwn(sections,requested)?requested:(admin?"orders":buyer?"catalog":"supply");
 const client=await createClient(true);
 const [result,products,checkout,summary]=await Promise.all([["settings","checkout","summary"].includes(section)?Promise.resolve({data:[],error:null}):section==="cases"?client.rpc("merch_cases"):client.rpc("merch_workspace",{p_section:section}),section==="quotes"&&!admin?client.rpc("merch_workspace",{p_section:"catalog"}):Promise.resolve({data:[],error:null}),(section==="settings"||buyer)?client.rpc("merch_checkout_view"):Promise.resolve({data:{},error:null}),section==="summary"?client.rpc("merch_operating_summary",{p_start:period.start,p_end:period.end}):Promise.resolve({data:{},error:null})]);
 return <main className="account-frame space-y-4"><header className="flex flex-wrap items-center justify-between gap-3"><div><p className="brand-mark">Loxada · Merchandise</p><h1 className="text-2xl font-semibold">{sections[section as keyof typeof sections]}</h1></div><Link className="secondary-button" href="/account">Account</Link></header>
 <nav aria-label="Business operations" className="flex flex-wrap gap-2">{Object.entries(sections).map(([id,label])=><Link key={id} href={"/account/business?section="+id} aria-current={section===id?"page":undefined} className={section===id?"primary-button":"secondary-button"}>{label}</Link>)}</nav>
 {result.error||products.error||checkout.error||summary.error?<p role="alert" className="management-card">Unable to load records. <Link href={"/account/business?section="+section} className="underline">Try again</Link></p>:<Business key={section} role={account.role} section={section} rows={result.data as Row[]} catalog={products.data as Row[]} checkout={checkout.data??{}} summary={summary.data??{}} period={period}/>}
 </main>
}
