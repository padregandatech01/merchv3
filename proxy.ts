import { createServerClient } from "@supabase/ssr";
import { NextResponse, type NextRequest } from "next/server";
import { cookieOptions, getConfig, sessionCookie } from "@/lib/supabase/config";

export async function proxy(request: NextRequest) {
  // A missing session cookie cannot authorize a protected route.
  // Avoid streaming a skeleton or calling Auth for anonymous navigation.
  if (!request.cookies.getAll().some(({ name }) => name === sessionCookie || name.startsWith(sessionCookie + "."))) {
    const response = NextResponse.redirect(new URL("/", request.url));
    response.headers.set("Cache-Control", "private, no-store");
    return response;
  }
  let response = NextResponse.next({ request });
  try {
    const { url, key } = getConfig();
    const client = createServerClient(url, key, {
      cookieOptions,
      cookies: {
        getAll: () => request.cookies.getAll(),
        setAll(values) {
          for (const { name, value } of values) request.cookies.set(name, value);
          response = NextResponse.next({ request });
          for (const { name, value, options } of values) response.cookies.set(name, value, options);
        },
      },
      global: { fetch: (input, init) => fetch(input, { ...init, cache: "no-store" }) },
    });
    await client.auth.getClaims();
  } catch {
    // The protected server page independently verifies the user and current account.
  }
  response.headers.set("Cache-Control", "private, no-store");
  return response;
}
export const config = { matcher: ["/account/:path*"] };
