import Link from "next/link";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {createClient} from "@/lib/supabase/server";
import CatalogFilters from "@/app/components/catalog-filters";
import Business from "@/app/components/business-workspace";
export const dynamic="force-dynamic";
type Row={id:string;name:string;[key:string]:unknown};
export default async function BusinessPage({searchParams}:{searchParams:Promise<{section?:string;start?:string;end?:string;q?:string;category?:string;min?:string;max?:string;after?:string;franchise?:string;size?:string}>}){
 const account=await getCurrentAccount();if(!account)redirect("/");
 const admin=account.role==="administrator",buyer=account.role==="buyer";
 const sections=admin?{products:"Products",catalog:"Inventory",relationships:"Suppliers",requests:"Supply requests",quotes:"Quotations",supply:"Receiving",orders:"Orders",cases:"Customer support",summary:"Performance",settings:"Checkout settings"}:buyer?{catalog:"Shop",checkout:"Cart",orders:"My orders",cases:"Support"}:{supply:"Orders",requests:"Requests",quotes:"Quotations",summary:"Performance"};
 const params=await searchParams;const requested=params.section??(admin?"orders":buyer?"catalog":"supply");
 const today=new Intl.DateTimeFormat("en-CA",{timeZone:"Asia/Manila",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const valid=(v:unknown):v is string=>typeof v==="string"&&/^\d{4}-\d{2}-\d{2}$/.test(v);
 const period={start:valid(params.start)?params.start:today.slice(0,7)+"-01",end:valid(params.end)?params.end:today};
 const section=Object.hasOwn(sections,requested)?requested:(admin?"orders":buyer?"catalog":"supply");
 const client=await createClient(true);
 const catalogMode=buyer&&section==="catalog";
 const clean=(v:unknown,max:number)=>typeof v==="string"?v.slice(0,max):"";
 const filters={q:clean(params.q,120),category:clean(params.category,100),min:clean(params.min,10),max:clean(params.max,10),franchise:clean(params.franchise,150),size:clean(params.size,100)};
 const minor=(v:string)=>/^\d{1,7}(\.\d{1,2})?$/.test(v)?Math.round(Number(v)*100):null;
 let cursor:unknown=null;try{if(typeof params.after==="string"&&params.after.length<1200)cursor=JSON.parse(params.after)}catch{}
 const catalogResult=catalogMode?await client.rpc("merch_catalog_v2",{p_search:filters.q,p_category:filters.category,p_min_minor:minor(filters.min),p_max_minor:minor(filters.max),p_cursor:cursor,p_franchise:filters.franchise,p_size:filters.size}):null;
 const data=catalogResult?.data as {rows?:Row[];categories?:string[];franchises?:string[];sizes?:string[];next?:unknown}|null;
 const nextParams=new URLSearchParams({section:"catalog",...filters});if(data?.next)nextParams.set("after",JSON.stringify(data.next));
 const [result,products,checkout,summary]=await Promise.all([catalogMode?Promise.resolve({data:data?.rows??[],error:catalogResult?.error??null}):["settings","checkout","summary"].includes(section)?Promise.resolve({data:[],error:null}):section==="cases"?client.rpc("merch_cases"):client.rpc("merch_workspace",{p_section:section}),section==="relationships"&&admin?client.rpc("merch_workspace",{p_section:"catalog"}):Promise.resolve({data:[],error:null}),(section==="settings"||buyer)?client.rpc("merch_checkout_view"):Promise.resolve({data:{},error:null}),section==="summary"?client.rpc("merch_operating_summary",{p_start:period.start,p_end:period.end}):Promise.resolve({data:{},error:null})]);
 return <main className="account-frame space-y-4"><header className="flex flex-wrap items-center justify-between gap-3"><div><p className="brand-mark">Loxada · Merchandise</p><h1 className="text-2xl font-semibold">{sections[section as keyof typeof sections]}</h1></div><Link className="secondary-button" href="/account">Account</Link></header>
 <nav aria-label="Business operations" className="flex flex-wrap gap-2">{Object.entries(sections).map(([id,label])=><Link key={id} href={"/account/business?section="+id} aria-current={section===id?"page":undefined} className={section===id?"primary-button":"secondary-button"}>{label}</Link>)}</nav>
 {catalogMode&&<CatalogFilters initial={filters} categories={data?.categories??[]} franchises={data?.franchises??[]} sizes={data?.sizes??[]}/>}
 {result.error||products.error||checkout.error||summary.error?<p role="alert" className="management-card">Unable to load records. <Link href={"/account/business?section="+section} className="underline">Try again</Link></p>:<Business key={section} role={account.role} section={section} rows={result.data as Row[]} catalog={products.data as Row[]} checkout={checkout.data??{}} summary={summary.data??{}} period={period} serverFiltered={catalogMode}/>}
 {catalogMode&&Boolean(data?.next)&&!result.error&&<Link className="secondary-button inline-block" href={"/account/business?"+nextParams.toString()}>Next page</Link>}
 {catalogMode&&Boolean(params.after)&&<Link className="secondary-button inline-block" href={"/account/business?"+new URLSearchParams({section:"catalog",...filters}).toString()}>First page</Link>}
 </main>
}
