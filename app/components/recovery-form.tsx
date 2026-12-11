"use client";
import { minimumPasswordLength } from "@/lib/auth/password-policy";
import {useActionState} from "react";
import {requestRecovery,resetPassword,type RecoveryState} from "@/app/actions/recovery";
export default function RecoveryForm({reset=false}:{reset?:boolean}){
 const [state,action,pending]=useActionState(reset?resetPassword:requestRecovery,{} as RecoveryState);
 return <form action={action} className="space-y-4" aria-busy={pending}>
 {reset?<><div><label className="field-label" htmlFor="password">New password</label><input className="field" id="password" name="password" type="password" minLength={minimumPasswordLength} maxLength={1024} required autoComplete="new-password"/></div><div><label className="field-label" htmlFor="confirm">Confirm password</label><input className="field" id="confirm" name="confirm" type="password" required minLength={minimumPasswordLength} maxLength={1024} autoComplete="new-password"/></div></>:<div><label className="field-label" htmlFor="email">Email</label><input className="field" id="email" name="email" type="email" required maxLength={254} autoComplete="email"/></div>}
 {state.error&&<p role="alert" className="text-sm text-red-700">{state.error}</p>}{state.notice&&<p role="status" className="text-sm">{state.notice}</p>}
 <button className="primary-button w-full" disabled={pending}>{pending?"Please wait…":reset?"Save password":"Send recovery link"}</button>
 </form>;
}
