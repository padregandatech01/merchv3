"use server";
import { minimumPasswordLength } from "@/lib/auth/password-policy";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { origin,recoveryCookie } from "@/lib/auth/enrollment-config";
import { sessionCookie } from "@/lib/supabase/config";
export type RecoveryState={error?:string;notice?:string};
export async function requestRecovery(_state:RecoveryState,f:FormData):Promise<RecoveryState>{
 const email=f.get("email");
 if(typeof email!=="string"||email.length>254||!email.includes("@"))return {error:"Enter your email address."};
 const jar=await cookies();
 jar.set(recoveryCookie,"pending",{httpOnly:true,secure:true,sameSite:"lax",path:"/",maxAge:600});
 try{const client=await createClient();await client.auth.resetPasswordForEmail(email.trim(),{redirectTo:origin+"/auth/recovery"});}catch{}
 return {notice:"If recovery is available for this address, check your inbox for a link."};
}
export async function resetPassword(_state:RecoveryState,f:FormData):Promise<RecoveryState>{
 const password=f.get("password"),confirm=f.get("confirm");const jar=await cookies();
 const marker=jar.get(recoveryCookie)?.value;
 if(!marker || !marker.startsWith("session:"))return {error:"Request a new recovery link."};
 if(typeof password!=="string"||password.length<minimumPasswordLength||password.length>1024||password!==confirm)return {error:`Use at least ${minimumPasswordLength} characters and matching passwords.`};
 try{
  const client=await createClient();const {data,error}=await client.auth.getUser();
  if(error||!data.user||!data.user.email_confirmed_at||data.user.is_anonymous)return {error:"Request a new recovery link."};
  const claims=await client.auth.getClaims();
  if(claims.error||typeof claims.data?.claims?.session_id!=="string"||marker!=="session:"+claims.data.claims.session_id+":"+data.user.id)return {error:"Request a new recovery link."};
  const changed=await client.auth.updateUser({password});
  if(changed.error)return {error:"Unable to change password. Request a new link."};
  // Provider global revocation is attempted. Browser session is always removed.
  try{await client.auth.signOut({scope:"global"});}catch{}
 }catch{return {error:"Unable to change password. Try again."};}
 jar.delete(recoveryCookie);
 for(const c of jar.getAll())if(c.name===sessionCookie||c.name.startsWith(sessionCookie+"."))jar.delete(c.name);
 redirect("/");
}
