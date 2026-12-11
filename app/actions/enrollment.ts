"use server";
import { minimumPasswordLength } from "@/lib/auth/password-policy";
import { redirect } from "next/navigation";
import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { readCurrentAccount } from "@/lib/auth/account";
import { origin, canManage, issuableRoles } from "@/lib/auth/enrollment-config";
import { isRole } from "@/lib/site";
import { signOut } from "./auth";

export type State = { error?: string; notice?: string; preview?: { role: string; message: string }; code?: string };
const val = (f: FormData, k: string) => typeof f.get(k) === "string" ? String(f.get(k)) : "";
const validCode = (s: string) => /^[0-9a-f]{64}$/.test(s);
const validEmail = (s: string) => s.length <= 254 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(s);
const validId = (s: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(s);
const denied = { error: "Unable to complete this request. Check your access and try again." };

export async function beginEnrollment(_state: State, f: FormData): Promise<State> {
  const email = val(f,"email").trim().toLowerCase(), code = val(f,"code").trim(), password = val(f,"password");
  const intent = val(f,"intent");
  if (!validEmail(email) || !validCode(code) || !password || password.length > 1024 || !["register","review"].includes(intent)) return {error:"Enter your email, password and access code."};
  try {
    const client = await createClient();
    // A code is bound to the verified recipient and role, not a client-selected role.
    const preflight = await client.rpc("enrollment_preflight",{p_email:email,p_code:code});
    if (preflight.error || preflight.data !== true) return {error:"This access code is unavailable. Contact the person who issued it."};
    if (intent === "register") {
      if (password.length < minimumPasswordLength) return {error:`Choose a password with at least ${minimumPasswordLength} characters.`};
      const result = await client.auth.signUp({email,password,options:{emailRedirectTo:origin+"/auth/confirm"}});
      if (result.error) return {error:"Unable to send account confirmation. Try again or contact the administrator."};
      // A returned session can indicate that email confirmation is disabled. Do not enroll.
      if (result.data.session) {
        await client.auth.signOut({scope:"local"});
        return {error:"Email verification is unavailable. Contact the administrator."};
      }
      return {notice:"Check your email to confirm your account. Then return here to continue."};
    }
    const result = await client.auth.signInWithPassword({email,password});
    if (result.error || !result.data.user || !result.data.user.email_confirmed_at || result.data.user.is_anonymous) return {error:"Unable to verify your account. Check your credentials and email confirmation."};
    const preview = await client.rpc("enrollment_preview",{p_code:code});
    if (preview.error || !preview.data || !isRole(preview.data.role)) return denied;
    return {preview:{role:preview.data.role,message:typeof preview.data.message==="string"?preview.data.message:""}};
  } catch { return denied; }
}

export async function resolveEnrollment(_state: State, f: FormData): Promise<State> {
  const code=val(f,"code").trim(), name=val(f,"name").trim(), decision=val(f,"decision");
  if (!validCode(code) || !["accept","decline"].includes(decision) || (decision==="accept" && (!name || name.length>120))) return {error:"Check your details and try again."};
  try {
    const client=await createClient();
    const {data,error}=await client.rpc("enrollment_resolve",{p_code:code,p_accept:decision==="accept",p_name:name});
    if(error || data?.state!== (decision==="accept"?"accepted":"declined")) return denied;
  } catch { return denied; }
  if(decision==="decline") await signOut();
  redirect("/account");
}

async function managerClient() {
  const client=await createClient();
  const {data,error}=await client.auth.getUser();
  if(error || !data.user || !data.user.email_confirmed_at || data.user.is_anonymous) throw new Error("Not authorized");
  const account=await readCurrentAccount(client);
  if(!account || !canManage(account.role)) throw new Error("Not authorized");
  return client;
}
export async function issueInvitation(_state:State,f:FormData):Promise<State> {
  const email=val(f,"email").trim().toLowerCase(),role=val(f,"role"),message=val(f,"message").trim();
  if(!validEmail(email)||!isRole(role)||!issuableRoles.includes(role)||message.length>1000) return {error:"Check the recipient and role."};
  try {
    const client=await managerClient();
    const {data,error}=await client.rpc("enrollment_issue",{p_email:email,p_role:role,p_message:message});
    if(error || !data || typeof data.code!=="string" || !validCode(data.code)) return denied;
    revalidatePath("/account/invitations");
    return {code:data.code,notice:"Share this access code securely with the recipient. It expires in seven days."};
  } catch {return denied;}
}
export async function manageEnrollment(_state:State,f:FormData):Promise<State> {
  const id=val(f,"id"),action=val(f,"action");
  if(!validId(id)||!["revoke","restrict","restore"].includes(action)) return denied;
  try{
    const client=await managerClient();
    const result=action==="revoke"?await client.rpc("enrollment_revoke",{p_id:id}):await client.rpc("enrollment_set_access",{p_id:id,p_active:action==="restore"});
    if(result.error || result.data!==true) return denied;
    revalidatePath(action==="revoke"?"/account/invitations":"/account/access");
    return {notice:action==="revoke"?"Invitation revoked.":action==="restrict"?"Access restricted.":"Access restored. A new sign-in is required."};
  }catch{return denied;}
}
