import Link from "next/link";
import {Suspense} from "react";
import {businessNavigation,businessSection} from "@/lib/business/navigation";
import BusinessSkeleton from "@/app/components/business-skeleton";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {createClient} from "@/lib/supabase/server";
import CatalogFilters from "@/app/components/catalog-filters";
import {CatalogShop,BuyerProduct,type CatalogRow,type ProductDetail} from "@/app/components/buyer-product";
import WarehouseAnalytics from "@/app/components/warehouse-analytics";
import SupplierPerformance from "@/app/components/supplier-performance";
import FinanceWorkspace from "@/app/components/finance-workspace";
import Business from "@/app/components/business-workspace";
import QuarantineWorkspace from "@/app/components/quarantine-workspace";
export const dynamic="force-dynamic";
type Row={id:string;name:string;[key:string]:unknown};
type Params={closed?:string;plan_sku?:string;section?:string;start?:string;end?:string;q?:string;category?:string;min?:string;max?:string;after?:string;franchise?:string;size?:string;sku?:string;origin?:string;order?:string;order_at?:string;order_after?:string};
export default async function BusinessPage({searchParams}:{searchParams:Promise<Params>}){
 const account=await getCurrentAccount();if(!account)redirect("/");
 const params=await searchParams;const section=businessSection(account.role,params.section);
 return <section className="space-y-4"><h1 className="text-2xl font-semibold">{businessNavigation(account.role)[section]}</h1><Suspense key={section} fallback={<BusinessSkeleton section={section==="catalog"&&account.role==="buyer"&&params.sku?"catalog-detail":section==="orders"&&account.role==="buyer"?(params.order?"buyer-order-detail":"buyer-order-history"):section} role={account.role}/>}><BusinessContent role={account.role} section={section} params={params}/></Suspense></section>;
}
async function BusinessContent({role,section,params}:{role:string;section:string;params:Params}){
 const admin=role==="administrator",buyer=role==="buyer";
 const today=new Intl.DateTimeFormat("en-CA",{timeZone:"Asia/Manila",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const valid=(v:unknown):v is string=>typeof v==="string"&&/^\d{4}-\d{2}-\d{2}$/.test(v);
 const period={start:valid(params.start)?params.start:today.slice(0,7)+"-01",end:valid(params.end)?params.end:today};
 if(admin&&section==="summary"){const c=await createClient(true);const {data,error}=await c.rpc("merch_analytics_inputs");return error?<p role="alert" className="management-card">Unable to load analytical inputs.</p>:<WarehouseAnalytics start={period.start} end={period.end} inputs={data}/>;}
 const client=await createClient(true);
 if(section==="quarantine"&&admin){
  const closed=params.closed==="1",after=typeof params.after==="string"&&params.after.length<=60?params.after:"";
  const {data,error}=await client.rpc("merch_quarantine_workspace",{p_closed:closed,p_after:after});
  return error?<p role="alert" className="management-card">Unable to load quarantined goods. <Link href="/account/business?section=quarantine" className="underline">Try again</Link></p>:<QuarantineWorkspace data={data} closed={closed} after={after}/>;
 }
 if(!admin&&!buyer&&section==="summary"){const {data,error}=await client.rpc("merch_supplier_performance",{p_start:period.start,p_end:period.end});if(error)return <p role="alert" className="management-card">Unable to load supplier performance. Check reporting dates.</p>;const planSku=typeof params.plan_sku==="string"&&data?.skus?.some((s:{sku_id:string})=>s.sku_id===params.plan_sku)?params.plan_sku:"";const plan=planSku?await client.rpc("merch_supplier_plan",{p_sku:planSku,p_start:period.start,p_end:period.end}):null;return <SupplierPerformance data={data} start={period.start} end={period.end} planSku={planSku} plan={plan?.error?{limitation:"Unable to load this supplier plan."}:plan?.data}/>;}
 if(section==="finance"&&admin){const {data,error}=await client.rpc("merch_finance_workspace");return error?<p role="alert" className="management-card">Unable to load financial remedies.</p>:<FinanceWorkspace data={data}/>;}
 if(section==="queue"){
  const {data,error}=await client.rpc("merch_work_queue");
  if(error)return <p role="alert" className="management-card">Unable to load work queue. <Link href="/account/business?section=queue">Try again</Link></p>;
  const tasks=(data??[]) as {priority:number;section:string;name:string;quantity:number}[];
  return tasks.length?<div className="space-y-2">{tasks.map(t=><Link key={t.section+":"+t.name} href={"/account/business?section="+t.section} className="management-card flex justify-between items-center gap-3"><span>{t.name}</span><span className="font-semibold">{t.quantity}</span></Link>)}</div>:<p className="management-card">No work currently awaiting action.</p>;
 }
 if(buyer&&section==="orders"){
  const uuid=(v:unknown):v is string=>typeof v==="string"&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);
  const date=(v:unknown):v is string=>typeof v==="string"&&v.length<50&&Number.isFinite(Date.parse(v));
  const base="/account/business?section=orders",history=new URLSearchParams({section:"orders"});if(date(params.order_at)&&uuid(params.order_after)){history.set("order_at",params.order_at);history.set("order_after",params.order_after);}
  const historyHref="/account/business?"+history.toString();
  if(params.order){
   if(!uuid(params.order))return <p className="management-card">Order not available. <Link href={historyHref}>Back to orders</Link></p>;
   const [result,checkout]=await Promise.all([client.rpc("merch_buyer_orders",{p_order:params.order}),client.rpc("merch_checkout_view")]);
   if(result.error||checkout.error)return <p role="alert" className="management-card">Unable to load order. <Link href={historyHref+"&order="+params.order} className="underline">Try again</Link></p>;
   if(!result.data)return <p className="management-card">Order not available. <Link href={historyHref}>Back to orders</Link></p>;
   return <div className="space-y-3"><Link className="underline text-sm" href={historyHref}>Back to orders</Link><Business key={params.order} role={role} section="orders" rows={[result.data as Row]} catalog={[]} checkout={checkout.data??{}} summary={{}} period={period} serverFiltered/></div>;
  }
  const result=await client.rpc("merch_buyer_orders",date(params.order_at)&&uuid(params.order_after)?{p_after:params.order_at,p_after_id:params.order_after}:{});
  if(result.error)return <p className="management-card" role="alert">Unable to load orders. <Link href={historyHref} className="underline">Try again</Link></p>;
  const orders=result.data as {rows:{id:string;name:string;state:string;accepted_at:string;total_minor:number;quantity:number;delivery_attempt_failed?:boolean}[];next:{at:string;id:string}|null};
  const stateLabel:Record<string,string>={awaiting_payment:"Awaiting payment",paid:"Paid",dispatched:"Dispatched",delivered:"Delivered",cancelled:"Cancelled",expired:"Expired"};
  return <div className="space-y-3">{!orders.rows.length?<p className="management-card">No orders on this page.</p>:orders.rows.map(o=><Link key={o.id} className="management-card flex flex-wrap justify-between gap-3" href={historyHref+"&order="+o.id}><div className="min-w-0 space-y-1"><p className="font-medium break-words">{o.name}</p><p className="text-sm">{new Date(o.accepted_at).toLocaleString("en-PH",{timeZone:"Asia/Manila"})} · {o.quantity} units</p><p className="text-sm">{o.delivery_attempt_failed?"Delivery attempt unsuccessful":stateLabel[o.state]??o.state.replaceAll("_"," ")}</p></div><div className="text-right"><p className="font-semibold">{new Intl.NumberFormat("en-PH",{style:"currency",currency:"PHP"}).format(o.total_minor/100)}</p><p className="text-sm underline">View order</p></div></Link>)}<div className="flex gap-2">{history.has("order_at")&&<Link href={base} className="secondary-button">Newest orders</Link>}{orders.next&&<Link href={base+"&order_at="+encodeURIComponent(orders.next.at)+"&order_after="+orders.next.id} className="secondary-button">Older orders</Link>}</div></div>;
 }
 const catalogMode=buyer&&section==="catalog";
 const clean=(v:unknown,max:number)=>typeof v==="string"?v.slice(0,max):"";
 const filters={q:clean(params.q,120),category:clean(params.category,100),min:clean(params.min,10),max:clean(params.max,10),franchise:clean(params.franchise,150),size:clean(params.size,100)};
 const minor=(v:string)=>/^\d{1,7}(\.\d{1,2})?$/.test(v)?Math.round(Number(v)*100):null;
 let cursor:unknown=null;try{if(typeof params.after==="string"&&params.after.length<1200)cursor=JSON.parse(params.after)}catch{}
 const browseParams=new URLSearchParams({section:"catalog"});Object.entries(filters).forEach(([k,v])=>{if(v)browseParams.set(k,v)});if(cursor&&typeof params.after==="string")browseParams.set("after",params.after);
 const browseHref="/account/business?"+browseParams.toString();
 if(catalogMode&&params.sku){const validId=(v:unknown):v is string=>typeof v==="string"&&/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v);if(!validId(params.sku))return <p className="management-card">Product unavailable. <Link href={browseHref}>Back to products</Link></p>;const detail=await client.rpc("merch_product_detail",{p_sku:params.sku});if(detail.error)return <p role="alert" className="management-card">Unable to load product. <Link href={browseHref+"&sku="+params.sku}>Try again</Link> · <Link href={browseHref}>Back to products</Link></p>;if(!detail.data)return <p className="management-card">This variant is no longer offered. <Link href={browseHref}>Back to products</Link></p>;return <BuyerProduct product={detail.data as ProductDetail} browseHref={browseHref} origin={validId(params.origin)?params.origin:params.sku}/>;}
 const catalogResult=catalogMode?await client.rpc("merch_catalog_v2",{p_search:filters.q,p_category:filters.category,p_min_minor:minor(filters.min),p_max_minor:minor(filters.max),p_cursor:cursor,p_franchise:filters.franchise,p_size:filters.size}):null;
 const data=catalogResult?.data as {rows?:Row[];categories?:string[];franchises?:string[];sizes?:string[];next?:unknown}|null;
 const nextParams=new URLSearchParams({section:"catalog",...filters});if(data?.next)nextParams.set("after",JSON.stringify(data.next));
 if(catalogMode)return <div className="space-y-4"><CatalogFilters initial={filters} categories={data?.categories??[]} franchises={data?.franchises??[]} sizes={data?.sizes??[]}/>{catalogResult?.error?<p role="alert" className="management-card">Unable to load products. <Link href={browseHref} className="underline">Try again</Link></p>:<CatalogShop rows={(data?.rows??[]) as unknown as CatalogRow[]} browseHref={browseHref} filtered={Object.values(filters).some(Boolean)}/>}<div className="flex gap-2">{Boolean(params.after)&&<Link className="secondary-button" href={"/account/business?"+new URLSearchParams({section:"catalog",...filters}).toString()}>First page</Link>}{Boolean(data?.next)&&!catalogResult?.error&&<Link className="secondary-button" href={"/account/business?"+nextParams.toString()}>Next page</Link>}</div></div>;
 const [result,products,checkout,summary]=await Promise.all([catalogMode?Promise.resolve({data:data?.rows??[],error:catalogResult?.error??null}):["settings","checkout","summary"].includes(section)?Promise.resolve({data:[],error:null}):section==="rights"?client.rpc("merch_rights_workspace"):section==="cases"?client.rpc("merch_cases"):client.rpc("merch_workspace",{p_section:section}),section==="relationships"&&admin?client.rpc("merch_workspace",{p_section:"catalog"}):Promise.resolve({data:[],error:null}),(section==="settings"||buyer)?client.rpc("merch_checkout_view"):Promise.resolve({data:{},error:null}),section==="summary"?client.rpc("merch_operating_summary",{p_start:period.start,p_end:period.end}):Promise.resolve({data:{},error:null})]);
 const disputeResult=section==="settlement"&&!result.error?await client.rpc("merch_supplier_disputes",{p_payables:(Array.isArray(result.data)?result.data as Row[]:[]).map(r=>r.id)}):null;
 return <div className="space-y-4">
 {catalogMode&&<CatalogFilters initial={filters} categories={data?.categories??[]} franchises={data?.franchises??[]} sizes={data?.sizes??[]}/>}
 {result.error||products.error||checkout.error||summary.error?<p role="alert" className="management-card">Unable to load records. <Link href={"/account/business?section="+section} className="underline">Try again</Link></p>:<Business key={section} role={role} section={section} rows={result.data as Row[]} catalog={products.data as Row[]} checkout={checkout.data??{}} summary={summary.data??{}} period={period} serverFiltered={catalogMode} disputes={disputeResult?.error?null:disputeResult?.data??{}}/>}
 {catalogMode&&Boolean(data?.next)&&!result.error&&<Link className="secondary-button inline-block" href={"/account/business?"+nextParams.toString()}>Next page</Link>}
 {catalogMode&&Boolean(params.after)&&<Link className="secondary-button inline-block" href={"/account/business?"+new URLSearchParams({section:"catalog",...filters}).toString()}>First page</Link>}
 </div>
}
