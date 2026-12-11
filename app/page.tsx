import Link from "next/link";
import {selfRoles} from "@/lib/auth/enrollment-config";
import SignInForm from "@/app/components/sign-in-form";
import { site } from "@/lib/site";

export default function Home() {
  return (
    <main className="login-frame">
      <section className="login-card" aria-labelledby="sign-in-title">
        <div className="mb-7">
          <p className="brand-mark">Loxada</p>
          <h1 id="sign-in-title" className="mt-2 text-2xl font-semibold tracking-tight">{site.name}</h1>
        </div>
        <SignInForm />
        <div className="mt-5 flex flex-wrap justify-between gap-3 text-sm"><Link className="underline" href="/join">{selfRoles.length ? "Create account" : "Accept invitation"}</Link><Link className="underline" href="/forgot-password">Forgot password?</Link></div>
      </section>
    </main>
  );
}
