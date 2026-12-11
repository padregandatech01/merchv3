import { getConfig } from "@/lib/supabase/config";

export const dynamic = "force-dynamic";
export const runtime = "nodejs";

export async function GET() {
  let ready = false;
  try {
    const { url, key } = getConfig();
    // Check the actual Data API with an anonymous, deliberately denied query.
    // A successful read is a failure of this readiness contract, not success.
    const result = await fetch(url + "/rest/v1/account_access?select=id&limit=1", {
      headers: { apikey: key, Accept: "application/json" },
      cache: "no-store",
      signal: AbortSignal.timeout(5000),
    });
    const body: unknown = await result.json();
    ready = (result.status === 401 || result.status === 403) &&
      typeof body === "object" && body !== null && "code" in body && body.code === "42501";
  } catch { /* no credentials, provider errors, or identity data returned */ }
  return Response.json({ status: ready ? "ready" : "unavailable" }, {
    status: ready ? 200 : 503, headers: { "Cache-Control": "no-store" },
  });
}
