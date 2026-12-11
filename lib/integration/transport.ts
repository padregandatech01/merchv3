import "server-only";
const peers = {
  "hq-v3-classroom": {
    "label": "Headquarters",
    "url": "https://zoaubnvmlsqkbtuzpuci.supabase.co",
    "env": "LOXADA_PEER_HQ_PUBLISHABLE_KEY"
  }
} as const;
type Peer=keyof typeof peers;
export type Packet={attempt_id:string;peer:string;raw:string;mac:string};
type ResponsePacket={raw:string;mac:string};
function config(peer:string){
 if(!Object.hasOwn(peers,peer))throw new Error("Peer unavailable");
 const p=peers[peer as Peer],key=process.env[p.env];
 if(!key?.startsWith("sb_publishable_"))throw new Error("Peer unavailable");
 return {url:p.url+"/rest/v1/rpc/loxada_exchange_v1",key};
}
async function rpc(peer:string,raw:string,mac:string){
 const {url,key}=config(peer);
 return fetch(url,{method:"POST",headers:{apikey:key,"Content-Type":"application/json",Accept:"application/json"},body:JSON.stringify({p_raw:raw,p_mac:mac}),cache:"no-store",redirect:"error",signal:AbortSignal.timeout(6000)});
}
export async function sendPacket(p:Packet):Promise<ResponsePacket>{
 if(typeof p.raw!=="string"||Buffer.byteLength(p.raw)>65536||!(/^[a-f0-9]{64}$/.test(p.mac)))throw new Error("Invalid packet");
 const r=await rpc(p.peer,p.raw,p.mac);
 if(!r.ok)throw new Error("Peer request failed");
 const result=await r.text();
 if(Buffer.byteLength(result)>150000)throw new Error("Response too large");
 const x=JSON.parse(result);
 if(typeof x?.raw!=="string"||Buffer.byteLength(x.raw)>65536||typeof x.mac!=="string"||!(/^[a-f0-9]{64}$/.test(x.mac)))throw new Error("Invalid peer response");
 return {raw:x.raw,mac:x.mac};
}
export async function probePeers(){
 return Promise.all(Object.keys(peers).map(async peer=>{
  let denied=false;
  try{const response=await rpc(peer,"{}", "0".repeat(64));const x=await response.json();denied=[401,403].includes(response.status)&&x.code==="42501";}catch{}
  return {peer,reachableAndUnsignedDenied:denied};
 }));
}
