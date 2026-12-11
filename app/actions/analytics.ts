"use server";
import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {sendPacket,type Packet} from "@/lib/integration/transport";
export type Cell={row:string;column:string;value:string;facts:number;rank:number|null};
export type Report={measure:string;row:string;column:string;coverage:string;last_applied_at:string|null;staged_events:number;quarantined_events:number;fact_count:number;cells:Cell[]};
export type AnalyticsState={report?:Report;error?:string};
export async function analyze(_state:AnalyticsState,form:FormData):Promise<AnalyticsState>{
 const query:Record<string,string|number>={};
 for(const key of ["measure","row","column","start","end","sku","customer","rank"]){const v=form.get(key);if(typeof v==="string")query[key]=v.trim();}
 query.n=Number(form.get("n")??10);
 try{
 const c=await createClient();const {data,error}=await c.auth.getUser();
 if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||(await readCurrentAccount(c))?.role!=="administrator")return {error:"Administrator access required."};
 const prepared=await c.rpc("merch_analytics_prepare",{p_query:query});if(prepared.error||!prepared.data)return {error:"Unable to prepare the analytical query."};
 const packet=prepared.data as Packet&{request_id:string};
 const signed=await sendPacket(packet);
 const finished=await c.rpc("merch_analytics_finish",{p_request:packet.request_id,p_attempt:packet.attempt_id,p_raw:signed.raw,p_mac:signed.mac});
 if(finished.error||finished.data?.status!=="accepted"||!finished.data?.report)return {error:"Headquarters did not return a verified result. Check dimensions and narrow the query, or retry."};
 return {report:finished.data.report as Report};
 }catch{return {error:"Headquarters analytics is unavailable. No result was assumed."};}
}