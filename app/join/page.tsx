import Link from "next/link";
import JoinForm from "./join-form";
import { site } from "@/lib/site";
import { selfRoles } from "@/lib/auth/enrollment-config";
export const dynamic="force-dynamic";
export default function JoinPage(){
 return <main className="login-frame"><section className="login-card">
 <p className="brand-mark">{site.name}</p><h1 className="mt-2 mb-5 text-2xl font-semibold">{selfRoles.length?"Create account":"Accept invitation"}</h1>
 <JoinForm/><Link className="mt-5 block text-sm underline" href="/">Back to sign in</Link>
 </section></main>;
}
