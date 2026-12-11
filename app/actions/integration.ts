"use server";
import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {canOperateIntegration,peerNames} from "@/lib/integration/scope";
import {sendPacket,type Packet} from "@/lib/integration/transport";
import {revalidatePath} from "next/cache";
export type SyncState={notice?:string;error?:string};
export async function syncPeer(_state:SyncState,f:FormData):Promise<SyncState>{
 const op=f.get("operation"),peer=f.get("peer");
 if(op!=="process"&&op!=="ping")return {error:"Invalid action."};
 try{
  const client=await createClient();
  const {data,error}=await client.auth.getUser();
  if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at)return {error:"Sign in again."};
  const a=await readCurrentAccount(client);
  if(!a||!canOperateIntegration(a.role))return {error:"Access denied."};
  if(op==="ping"){
   if(typeof peer!=="string"||!Object.hasOwn(peerNames,peer))return {error:"Invalid peer."};
   const queued=await client.rpc("integration_ping",{p_peer:peer});
   if(queued.error)return {error:"Unable to queue connection check."};
  }
  let processed=0,review=0,staged=0,uncertain=0;
  for(let i=0;i<3;i++){
   const prepared=await client.rpc("integration_prepare");
   if(prepared.error){uncertain++;break;}
   if(!prepared.data)break;
   const packet=prepared.data as Packet;
   try{
    // Network request is outside local DB transactions. Only DB-verified receipts change disposition.
    const response=await sendPacket(packet);
    const result=await client.rpc("integration_finish",{p_attempt:packet.attempt_id,p_raw:response.raw,p_mac:response.mac});
    if(result.error){uncertain++;continue;}
    if(result.data==="done")processed++;
    else if(result.data==="review")review++;
    else staged++;
   }catch{uncertain++;} // lease expiry enables bounded retry of the original effect, never blind acceptance
  }
  revalidatePath("/account/connections");
  return {notice:`${processed} completed · ${staged} awaiting dependency · ${review} need review · ${uncertain} awaiting retry.`};
 }catch{return {error:"Unable to process connections. Try again."};}
}
