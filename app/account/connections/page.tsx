import Link from "next/link";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {createClient} from "@/lib/supabase/server";
import {canOperateIntegration,peerNames} from "@/lib/integration/scope";
import ConnectionForm from "./connection-form";
export const dynamic="force-dynamic";
type Job={id:string;peer:string;operation:string;state:string;attempts:number;last_status:string|null;created_at:string;next_at:string};
const names:Record<string,string>={"ping":"Connection check","warehouse.event":"Warehouse transfer","authority.intent":"Authorization request","authority.grant":"Authorization delivery","authority.terminal":"Authorization outcome"};
const statuses:Record<string,string>={pending:"Waiting",inflight:"Awaiting response",done:"Completed",review:"Needs review"};
export default async function Connections(){
 const a=await getCurrentAccount();if(!a||!canOperateIntegration(a.role))redirect("/account");
 const client=await createClient(true);const {data,error}=await client.rpc("integration_status");
 if(error)throw new Error("Unable to load connections");
 const jobs=(Array.isArray(data?.jobs)?data.jobs:[]) as Job[];
 const peers=(Array.isArray(data?.peers)?data.peers:[]) as {peer:string}[];
 return <main className="account-frame space-y-4"><Link href="/account" className="text-sm underline">Back to account</Link>
 <h1 className="text-xl font-semibold">System connections</h1>
 <section className="management-card space-y-3"><h2 className="font-semibold">Connections</h2>
 {peers.length===0?<p className="text-sm">No active peer credentials.</p>:peers.map(p=><div key={p.peer} className="management-row"><span className="font-medium">{peerNames[p.peer as keyof typeof peerNames]??"Unknown system"}</span><ConnectionForm peer={p.peer}/></div>)}
 <ConnectionForm/></section>
 <section className="management-card"><h2 className="font-semibold mb-3">Recent transfers</h2>
 {jobs.length===0?<p className="text-sm text-neutral-600">No transfers yet.</p>:jobs.map(j=><div className="management-row" key={j.id}><div><p className="text-sm font-semibold">{names[j.operation]??"Transfer"}</p><p className="text-sm text-neutral-600">{peerNames[j.peer as keyof typeof peerNames]??"Unknown system"} · {new Date(j.created_at).toLocaleString("en-PH",{timeZone:"Asia/Manila"})}</p></div><span className="text-sm">{statuses[j.state]??j.state}</span></div>)}</section>
 </main>;
}
