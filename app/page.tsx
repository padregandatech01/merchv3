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
      </section>
    </main>
  );
}
