import Link from "next/link";import {redirect} from "next/navigation";import {getCurrentAccount} from "@/lib/auth/account";import {canManage} from "@/lib/auth/enrollment-config";import {createClient} from "@/lib/supabase/server";import {isRole,site} from "@/lib/site";import {IssueForm,ManageForm} from "../management-forms";
export const dynamic="force-dynamic";
type Invitation={id:string;email:string;role:string;state:string;expires_at:string};
export default async function Invitations(){
 const a=await getCurrentAccount();if(!a||!canManage(a.role))redirect("/account");
 const client=await createClient(true);const {data,error}=await client.rpc("enrollment_list_invites");if(error)throw new Error("Unable to load invitations");
 const rows=(Array.isArray(data)?data:[]) as Invitation[];
 return <main className="account-frame space-y-4"><Link href="/account" className="text-sm underline">Back to account</Link><h1 className="text-xl font-semibold">Invitations</h1><section className="management-card"><h2 className="mb-4 font-semibold">Issue access</h2><IssueForm/></section><section className="management-card"><h2 className="mb-3 font-semibold">Recent invitations</h2>{rows.length===0?<p className="text-sm text-neutral-600">No invitations yet.</p>:rows.map(r=><div className="management-row" key={r.id}><div className="min-w-0"><p className="break-words text-sm font-semibold">{r.email}</p><p className="text-sm">{isRole(r.role)?site.roles[r.role]:r.role} · {r.state}</p>{r.state==="open"&&<p className="text-xs text-neutral-600">Expires {new Date(r.expires_at).toLocaleDateString("en-PH",{timeZone:"Asia/Manila"})}</p>}</div>{r.state==="open"&&<ManageForm id={r.id} action="revoke" label="Revoke"/>}</div>)}</section></main>;
}
