"use client";
import {useActionState} from "react";import {issueInvitation,manageEnrollment,type State} from "@/app/actions/enrollment";import {issuableRoles,selfRoles} from "@/lib/auth/enrollment-config";import {site} from "@/lib/site";
export function IssueForm(){
 const [state,action,pending]=useActionState(issueInvitation,{} as State);
 return <form action={action} className="space-y-3" aria-busy={pending}>
 <label className="field-label" htmlFor="email">Recipient email</label><input className="field" type="email" name="email" id="email" required maxLength={254}/>
 <label className="field-label" htmlFor="role">Account type</label><select className="field" name="role" id="role" required>{issuableRoles.map(r=><option key={r} value={r}>{site.roles[r]}{selfRoles.includes(r)?" (admission)":""}</option>)}</select>
 <label className="field-label" htmlFor="message">Message (optional)</label><textarea className="field" name="message" id="message" maxLength={1000} rows={3}/>
 {state.error&&<p className="text-sm text-red-700" role="alert">{state.error}</p>}
 {state.code&&<div className="rounded-lg border p-3"><p className="text-sm" role="status">{state.notice}</p><p className="mt-2 break-all font-mono text-sm select-all">{state.code}</p></div>}
 <button className="primary-button" disabled={pending}>{pending?"Issuing…":"Issue code"}</button>
 </form>;
}
export function ManageForm({id,action:kind,label}:{id:string;action:string;label:string}){
 const [state,action,pending]=useActionState(manageEnrollment,{} as State);
 return <form action={action} className="shrink-0 space-y-1"><input type="hidden" name="id" value={id}/><input type="hidden" name="action" value={kind}/><button className="secondary-button" disabled={pending}>{pending?"Saving…":label}</button>{state.error&&<p className="max-w-32 text-xs text-red-700" role="alert">{state.error}</p>}{state.notice&&<p className="max-w-32 text-xs" role="status">{state.notice}</p>}</form>;
}
