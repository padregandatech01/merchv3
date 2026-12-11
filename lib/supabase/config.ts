import { site } from "@/lib/site";

export const sessionCookie = "loxada-" + site.slug + "-auth";
export const cookieOptions = {
  name: sessionCookie,
  path: "/",
  sameSite: "lax" as const,
  secure: process.env.NODE_ENV === "production",
  httpOnly: true,
};

export function getConfig() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  // This deployment is intentionally bound to one V3 project.
  // Reject legacy or cross-department targets before sending credentials.
  if (url !== "https://" + site.projectRef + ".supabase.co" ||
      !key || !key.startsWith("sb_publishable_")) {
    throw new Error("Application connection unavailable");
  }
  return { url, key };
}
