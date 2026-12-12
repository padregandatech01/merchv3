"use server";
import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {revalidatePath} from "next/cache";
import {sendPacket,type Packet} from "@/lib/integration/transport";
export type Cell={row:string;column:string;value:string;facts:number;rank:number|null};
export type Report={review_id?:string;recorded_decision?:string|null;analysis?:string;revision_id?:string;captured_at?:string;limitation?:string;details?:{model?:string;forecast_units?:number;forecast_start?:string;forecast_end?:string;selected_mae?:number;moving_average_mae?:number;naive_mae?:number;earlier_start?:string;earlier_end?:string;later_start?:string;later_end?:string;interpretation?:string};recommendation?:{target_units:number;gap_units:number;available_units:number;incoming_units:number;uncertain_incoming_units?:number;later_incoming_units?:number;lead_days:number;safety_units:number;pack_size:number;quote_quantity:number;unit_cost_minor:number;options:{budget_id:string;budget_label:string;available_minor:string;quantity:number;cost_minor:string;unmet_units:number;excess_units:number}[]};recommendation_notice?:string;inventory_observed_at?:string;budget_observed_at?:string;measure:string;row:string;column:string;coverage:string;last_applied_at:string|null;staged_events:number;quarantined_events:number;fact_count:number;cells:Cell[]};
export type AnalyticsState={report?:Report;error?:string};
export async function analyze(_state:AnalyticsState,form:FormData):Promise<AnalyticsState>{
 const query:Record<string,string|number>={};
 for(const key of ["analysis","measure","row","column","start","end","sku","customer","supplier","rank","revision_id","quote_id"]){const v=form.get(key);if(typeof v==="string")query[key]=v.trim();}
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
export type SetupState={notice?:string;error?:string};
export async function analyticsSetup(_state:SetupState,form:FormData):Promise<SetupState>{
 try{
 const c=await createClient();const {data,error}=await c.auth.getUser();
 if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||(await readCurrentAccount(c))?.role!=="administrator")return {error:"Administrator access required."};
 const op=form.get("operation");
 if(op==="capture"){
 const start=String(form.get("start")??""),end=String(form.get("end")??""),key=String(form.get("key")??"");
 if(!/^\d{4}-\d{2}-\d{2}$/.test(start)||!/^\d{4}-\d{2}-\d{2}$/.test(end))return {error:"Choose completed calendar days."};
 const next=new Date(end+"T00:00:00Z");next.setUTCDate(next.getUTCDate()+1);
 const res=await c.rpc("merch_capture_period",{p_start:start,p_end_exclusive:next.toISOString().slice(0,10),p_key:key});
 if(res.error)return {error:res.error.message==="source evidence mismatch"?"Reporting period cannot be sealed: operational records and export evidence do not reconcile. Investigate the source discrepancy.":"Choose completed days, up to three years and at most 10,000 events."};
 revalidatePath("/account/business");return {notice:"Source revision captured. Scheduled transfer and reconciliation are pending."};
 }
 if(op==="policy"){
 const units=Number(form.get("safety"));if(!Number.isSafeInteger(units)||units<0||units>1000000)return {error:"Enter a valid safety-stock quantity."};
 const res=await c.rpc("merch_replenishment_policy",{p_sku:String(form.get("sku")),p_units:units,p_evidence:String(form.get("evidence"))});
 if(res.error)return {error:"Policy could not be recorded."};
 revalidatePath("/account/business");return {notice:"Safety-stock policy recorded."};
 }
 return {error:"Invalid action."};
 }catch{return {error:"Unable to save analytical configuration."};}
}
export async function decideReplenishment(_state:SetupState,form:FormData):Promise<SetupState>{
 try{
 const c=await createClient();const {data,error}=await c.auth.getUser();
 if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||(await readCurrentAccount(c))?.role!=="administrator")return {error:"Administrator access required."};
 const p:Record<string,string>={};for(const key of ["id","decision","rationale","budget_id","terms"]){const v=form.get(key);if(typeof v==="string"&&v.trim())p[key]=v.trim();}
 if(!p.id||!["accepted","rejected","deferred"].includes(p.decision)||!p.rationale)return {error:"Choose a decision and record the reason."};
 const r=await c.rpc("merch_decide_replenishment",{p_data:p});
 if(r.error){const msg=r.error.message;return {error:msg==="replenishment inputs changed; analyze again"?"The inventory, quotation or policy changed. Run the analysis again.":msg==="quotation already linked to a replenishment decision"?"This quotation already has an accepted replenishment decision. Review it in procurement.":msg==="replenishment decision already recorded"?"A decision has already been recorded for this report.":msg==="new quantity requires a revision request"?"Provide the supplier revision requirements.":"Unable to record the decision. Review the current recommendation and try again."};}
 revalidatePath("/account/business");return {notice:p.decision==="accepted"?"Decision recorded in procurement context. Review the existing quotation or requested revision before seeking authority. No commitment has been made.":"Decision and its rationale recorded."};
 }catch{return {error:"Unable to record the decision."};}
}

export type EvaluationState={notice?:string;error?:string};
export async function evaluateForecast(_state:EvaluationState,form:FormData):Promise<EvaluationState>{
 try{
  const c=await createClient();const {data,error}=await c.auth.getUser();
  if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||(await readCurrentAccount(c))?.role!=="administrator")return {error:"Administrator access required."};
  const forecast=String(form.get("forecast")??""),revision=String(form.get("revision")??"");
  if(!forecast||!revision)return {error:"Select a reconciled revision of the completed forecast week."};
  const prepared=await c.rpc("merch_prepare_forecast_evaluation",{p_forecast:forecast,p_revision:revision});
  if(prepared.error||!prepared.data)return {error:"The forecast or actual reporting revision is not eligible for evaluation."};
  const packet=prepared.data as Packet&{request_id:string};
  const signed=await sendPacket(packet);
  const finished=await c.rpc("merch_analytics_finish",{p_request:packet.request_id,p_attempt:packet.attempt_id,p_raw:signed.raw,p_mac:signed.mac});
  if(finished.error||finished.data?.status!=="accepted")return {error:"Headquarters did not return a verified actual report."};
  const result=await c.rpc("merch_record_forecast_evaluation",{p_forecast:forecast,p_revision:revision,p_actual:packet.request_id});
  if(result.error)return {error:"Actual evidence did not match the forecast scope or revision. No evaluation was recorded."};
  revalidatePath("/account/business");
  return {notice:`Recorded: ${result.data.delivered_units} delivered units, absolute error ${result.data.absolute_error} units.`};
 }catch{return {error:"Verified forecast evaluation is unavailable. No actual outcome was assumed."};}
}
