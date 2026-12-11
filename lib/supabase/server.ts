import { createServerClient } from "@supabase/ssr";
import { cookies } from "next/headers";
import { cookieOptions, getConfig } from "./config";

export async function createClient(readOnly = false) {
  const { url, key } = getConfig();
  const jar = await cookies();
  return createServerClient(url, key, {
    cookieOptions,
    cookies: {
      getAll: () => jar.getAll(),
      setAll(values) {
        if (readOnly) return; // Proxy handles session refresh before protected rendering.
        for (const { name, value, options } of values) jar.set(name, value, options);
      },
    },
    global: { fetch: (input, init) => fetch(input, { ...init, cache: "no-store" }) },
  });
}
