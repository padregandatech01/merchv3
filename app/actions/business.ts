"use server";
import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {revalidatePath} from "next/cache";
export type BusinessState={error?:string;notice?:string};
export async function businessCommand(_previous:BusinessState, form:FormData):Promise<BusinessState>{
 const action=form.get("operation");
 if(typeof action!=="string")return {error:"Invalid action."};
 if(action==="place_order"&&form.get("terms_accepted")!=="yes")return {error:"Review and accept the exact customer terms."};
 const payload:Record<string,string>={};
 for(const name of ["id","key","sku","quantity","revision","revision_event","terms_id","advance","cost","compensation_method","fixed_fee","terms","valid_until","evidence","code","name","category","franchise","variant_label","size_label","description","rights","postal_code","recipient","address","enabled","reservation_minutes","quote_minutes","required_by","lead_days","pack_size","rights_terms","holder","covered_version","distribution","manufacture","promotion","restrictions","valid_from","valid_to","payment_due_days","invoice_ref","disposition","line","return_id","decision","sellable","quarantined","disposed","reason","message","state"]){
  const value=form.get(name);if(typeof value==="string")payload[name]=value.trim();
 }
 if(action==="submit_quote"&&payload.compensation_method==="fixed_fee_allocated"){
  const match=/^(\d{1,13})(?:\.(\d{1,2}))?$/.exec(payload.fixed_fee??"");if(!match)return {error:"Enter the exact fixed total."};
  const minor=Number(match[1])*100+Number((match[2]??"").padEnd(2,"0"));if(minor<=0||!Number.isSafeInteger(minor))return {error:"Enter a valid fixed total."};
  payload.fixed_fee_minor=String(minor);delete payload.cost;
 }delete payload.fixed_fee;
 if(payload.advance){const match=/^(\d{1,13})(?:\.(\d{1,2}))?$/.exec(payload.advance);if(!match)return {error:"Enter a valid agreed advance."};payload.advance_minor=String(Number(match[1])*100+Number((match[2]??"").padEnd(2,"0")));}delete payload.advance;
 if(payload.cost){const match=/^(\d{1,7})(?:\.(\d{1,2}))?$/.exec(payload.cost);if(!match)return {error:"Enter a valid peso amount."};payload.cost=String(Number(match[1])*100+Number((match[2]??"").padEnd(2,"0")));}
 for(const k of ["valid_from","valid_to"])if(payload[k])payload[k]+=":00+08:00";
 for(const k of ["distribution","manufacture","promotion"])if(action==="record_rights")payload[k]=String(payload[k]==="true");
 if(payload.valid_until)payload.valid_until=payload.valid_until+"T23:59:59+08:00";
 try{
  const client=await createClient();
  const {data,error}=await client.auth.getUser();
  if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||!await readCurrentAccount(client))return {error:"Sign in again."};
  const checkout=["configure_checkout","set_shipping","disable_shipping","prepare_quote","place_order","classroom_payment","cancel_unpaid"].includes(action);
  const cart=["set_cart","remove_cart","quote_cart"].includes(action);
  const cases=["open_case","reply_case","update_case"].includes(action);
  const remedy=["request_return","authorize_return","decline_return","receive_return","inspect_return","propose_refund"].includes(action);
  const finance=["assess_refund","expire_refund_authority","initiate_refund","confirm_classroom_refund"].includes(action);
  const cancellation=["request_paid_cancel","approve_paid_cancel","decline_paid_cancel","propose_cancel_component","complete_paid_cancel"].includes(action);
  const result=action==="record_supplier_completion"?await client.rpc("merch_record_supplier_completion",{p_data:payload}):action==="quarantine_release"?await client.rpc("merch_quarantine_command",{p_data:payload}):action.startsWith("supplier_dispute_")?await client.rpc("merch_supplier_dispute_command",{p_action:action.slice("supplier_dispute_".length),p_data:payload}):action.startsWith("replacement_")?await client.rpc("merch_replacement_command",{p_action:action.slice("replacement_".length),p_data:payload}):action==="recover_stock"?await client.rpc("merch_recover_stock",{p_data:payload}):["record_count","reconcile_count_loss"].includes(action)?await client.rpc("merch_inventory_count",{p_action:action,p_data:payload}):["record_pick","record_pack"].includes(action)?await client.rpc("merch_prepare_fulfillment",{p_action:action,p_data:payload}):["propose_nonfinancial_resolution","acknowledge_nonfinancial_resolution"].includes(action)?await client.rpc("merch_nonfinancial_resolution",{p_action:action,p_data:payload}):action==="process_routine_cancel"?await client.rpc("merch_process_routine_cancel",{p_order:payload.id}):["record_permanent_shortfall","propose_shortfall_refund","review_shortfall_shipping","complete_permanent_shortfall"].includes(action)?await client.rpc("merch_shortfall_command",{p_action:action,p_data:payload}):action==="record_delivery_observation"?await client.rpc("merch_record_delivery_observation",{p_data:payload}):action==="record_sale_adjustment"?await client.rpc("merch_record_sale_adjustment",{p_data:payload}):cancellation?await client.rpc("merch_paid_cancel_command",{p_action:action,p_data:payload}):finance?await client.rpc("merch_finance_command",{p_action:action,p_data:payload}):action==="dispose_return"?await client.rpc("merch_dispose_return",{p_data:payload}):remedy?await client.rpc("merch_remedy_command",{p_action:action,p_data:payload}):["publish_media","withdraw_media"].includes(action)?await client.rpc("merch_media_command",{p_action:action==="publish_media"?"publish":"withdraw",p_data:payload}):action==="expire_unpaid"?await client.rpc("merch_expire_unpaid"):await client.rpc(["record_rights","revoke_rights"].includes(action)?"merch_rights_command":cart?"merch_cart_command":checkout?"merch_checkout_command":cases?"merch_case_command":"merch_command",{p_action:action,p_data:payload});
  if(result.error)return {error:result.error.code==="42501"?"Access denied.":["quotation no longer current","quotation revision changed or not permitted"].includes(result.error.message)?"The quotation has changed or is no longer available. Review the current version.":result.error.message==="supplier completion evidence changed"?"The agreement evidence changed. Review the current order before recording completion.":result.error.message==="quantity exceeds current quarantined custody"?"The available quarantined quantity changed. Reload the record.":result.error.message==="concern changed; reload"?"The concern changed. Reload the current record before responding.":result.error.message==="publish a reviewed product image before offering this item"?"A published product photo is required before this item can be offered.":["customer terms changed; review a new quote","confirm exact customer terms"].includes(result.error.message)? "The customer terms changed or were not confirmed. Review a new quote.":result.error.message==="cancellation terms changed; review a new quote"?"The cancellation terms changed. Review a new delivery quote before placing the order.":"This action could not be completed. Check the current record and your inputs."};
  revalidatePath("/account/business","layout");
  return {notice:action==="expire_unpaid"?String(result.data)+" expired reservations released.":action==="set_cart"?"Cart updated.":action==="quote_cart"?"Delivery quote ready.":action==="place_order"?"Order placed.":"Saved."};
 }catch{return {error:"Unable to save. Try again."};}
}
