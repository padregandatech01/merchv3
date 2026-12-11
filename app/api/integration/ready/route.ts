import {probePeers} from "@/lib/integration/transport";
export const dynamic="force-dynamic";
export const runtime="nodejs";
export async function GET(){
 const checks=await probePeers();
 const ok=checks.every(x=>x.reachableAndUnsignedDenied);
 return Response.json({status:ok?"ready":"unavailable",peers:checks.length,denied:checks.filter(x=>x.reachableAndUnsignedDenied).length},{status:ok?200:503,headers:{"Cache-Control":"no-store"}});
}
