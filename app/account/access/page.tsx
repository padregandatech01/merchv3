import Link from "next/link";import {redirect} from "next/navigation";import {getCurrentAccount} from "@/lib/auth/account";import {canManage} from "@/lib/auth/enrollment-config";import {createClient} from "@/lib/supabase/server";import {isRole,site} from "@/lib/site";import {ManageForm} from "../management-forms";
export const dynamic="force-dynamic";
type Participant={id:string;display_name:string;role:string;active:boolean};
export default async function Access(){
 const a=await getCurrentAccount();if(!a||!canManage(a.role))redirect("/account");
 const client=await createClient(true);const {data,error}=await client.rpc("enrollment_list_accounts");if(error)throw new Error("Unable to load accounts");
 const rows=(Array.isArray(data)?data:[]) as Participant[];
 return <main className="account-frame space-y-4"><Link href="/account" className="text-sm underline">Back to account</Link><h1 className="text-xl font-semibold">Account access</h1><section className="management-card">{rows.length===0?<p className="text-sm text-neutral-600">No accounts to manage yet.</p>:rows.map(r=><div className="management-row" key={r.id}><div className="min-w-0"><p className="break-words font-semibold">{r.display_name}</p><p className="text-sm">{isRole(r.role)?site.roles[r.role]:r.role} · {r.active?"Active":"Restricted"}</p></div><ManageForm id={r.id} action={r.active?"restrict":"restore"} label={r.active?"Restrict":"Restore"}/></div>)}</section></main>;
}
