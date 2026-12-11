"use server";

import { redirect } from "next/navigation";
import { cookies } from "next/headers";
import { createClient } from "@/lib/supabase/server";
import { sessionCookie } from "@/lib/supabase/config";
import { readCurrentAccount } from "@/lib/auth/account";

export type SignInState = { error: string };

async function clearLocalSession() {
  const jar = await cookies();
  for (const cookie of jar.getAll()) {
    if (cookie.name === sessionCookie || cookie.name.startsWith(sessionCookie + ".")) {
      jar.delete(cookie.name);
    }
  }
}

export async function signIn(_state: SignInState, formData: FormData): Promise<SignInState> {
  const rawEmail = formData.get("email");
  const password = formData.get("password");
  if (typeof rawEmail !== "string" || typeof password !== "string") return { error: "Enter your email and password." };
  const email = rawEmail.trim();
  if (!email || email.length > 254 || !password || password.length > 1024) return { error: "Enter a valid email and password." };
  const denied = { error: "Sign-in failed. Check your credentials or account access." };
  try {
    const client = await createClient();
    const { data, error } = await client.auth.signInWithPassword({ email, password });
    if (error || !data.user) return denied;
    if (data.user.is_anonymous || !data.user.email_confirmed_at || !(await readCurrentAccount(client))) {
      try { await client.auth.signOut({ scope: "local" }); } finally { await clearLocalSession(); }
      return denied;
    }
  } catch {
    await clearLocalSession();
    return { error: "Unable to sign in right now. Try again." };
  }
  redirect("/account/business");
}

export async function signOut() {
  try {
    const client = await createClient();
    await client.auth.signOut({ scope: "local" });
  } catch {
    // Even during provider failure, remove this browser session. Remote revocation is not guaranteed.
  } finally {
    await clearLocalSession();
  }
  redirect("/");
}
