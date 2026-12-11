"use client";
import { minimumPasswordLength } from "@/lib/auth/password-policy";
import { useActionState,useState } from "react";
import { beginEnrollment,resolveEnrollment,type State } from "@/app/actions/enrollment";
import { site,isRole } from "@/lib/site";
import { selfRoles } from "@/lib/auth/enrollment-config";
const initial:State={};
export default function JoinForm(){
 const [state,action,pending]=useActionState(beginEnrollment,initial);
 const [passwordError, setPasswordError] = useState("");
 const [decision,resolve,resolving]=useActionState(resolveEnrollment,initial);
 const [code,setCode]=useState(""),[email,setEmail]=useState(""),[visible,setVisible]=useState(false);
 if(state.preview && isRole(state.preview.role)) return <form action={resolve} className="space-y-4">
 <p className="font-semibold">{site.roles[state.preview.role]}</p>
 {state.preview.message && <p className="whitespace-pre-wrap break-words text-sm">{state.preview.message}</p>}
 <input type="hidden" name="code" value={code}/>
 <label className="field-label" htmlFor="name">Display name</label><input className="field" id="name" name="name" maxLength={120} autoComplete="name" />
 {decision.error&&<p role="alert" className="text-sm text-red-700">{decision.error}</p>}
 <button className="primary-button w-full" name="decision" value="accept" disabled={resolving}>{selfRoles.includes(state.preview.role)?"Create account":"Accept invitation"}</button>
 <button className="secondary-button w-full" name="decision" value="decline" disabled={resolving}>{selfRoles.includes(state.preview.role)?"Cancel":"Decline"}</button>
 </form>;
 return <form action={action} onSubmit={event => {
  const submitter = (event.nativeEvent as SubmitEvent).submitter;
  const reviewing = submitter instanceof HTMLButtonElement && submitter.value === "review";
  const password = new FormData(event.currentTarget).get("password");
  if (!reviewing && typeof password === "string" && password.length < minimumPasswordLength) {
   event.preventDefault();
   setPasswordError(`Choose a password with at least ${minimumPasswordLength} characters.`);
   event.currentTarget.querySelector<HTMLInputElement>("#password")?.focus();
  } else {
   setPasswordError("");
  }
 }} className="space-y-4" aria-busy={pending}>
 <div><label className="field-label" htmlFor="code">Access code</label><input className="field" id="code" name="code" value={code} onChange={e=>setCode(e.target.value)} required maxLength={64} autoComplete="off" spellCheck={false}/></div>
 <div><label className="field-label" htmlFor="email">Email</label><input className="field" id="email" name="email" type="email" required maxLength={254} value={email} onChange={e=>setEmail(e.target.value)} autoComplete="username"/></div>
 <div><label className="field-label" htmlFor="password">Password</label><div className="password-field"><input id="password" name="password" type={visible?"text":"password"} required maxLength={1024} autoComplete="current-password"/><button type="button" aria-pressed={visible} onClick={()=>setVisible(!visible)}>{visible?"Hide":"Show"}</button></div></div>
 {passwordError&&<p role="alert" className="text-sm text-red-700">{passwordError}</p>}
 {state.error&&<p role="alert" className="text-sm text-red-700">{state.error}</p>}
 {state.notice&&<p role="status" className="text-sm">{state.notice}</p>}
 <button className="primary-button w-full" name="intent" value="register" disabled={pending}>{pending?"Please wait…":"Create account"}</button>
 <button className="secondary-button w-full" name="intent" value="review" disabled={pending}>Continue with verified account</button>
 </form>;
}
