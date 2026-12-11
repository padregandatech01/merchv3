import {cache} from "react";
import { createClient } from "@/lib/supabase/server";
import { isRole, type AccountRole } from "@/lib/site";

export type Account = { id: string; role: AccountRole; display_name: string };
type Client = Awaited<ReturnType<typeof createClient>>;

export async function readCurrentAccount(client: Client): Promise<Account | null> {
  const { data, error } = await client.from("account_access")
    .select("id,role,display_name").maybeSingle();
  if (error) throw new Error("Account access unavailable");
  if (!data || typeof data.id !== "string" || !isRole(data.role) ||
      typeof data.display_name !== "string") return null;
  return { id: data.id, role: data.role, display_name: data.display_name };
}
export const getCurrentAccount=cache(async function(): Promise<Account | null> {
  const client = await createClient(true);
  const { data, error } = await client.auth.getUser();
  if (error || !data.user || data.user.is_anonymous || !data.user.email_confirmed_at) return null;
  return readCurrentAccount(client);
});
