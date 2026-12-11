"use client";
import { useActionState, useState } from "react";
import { signIn, type SignInState } from "@/app/actions/auth";

const initial: SignInState = { error: "" };
export default function SignInForm() {
  const [state, action, pending] = useActionState(signIn, initial);
  const [email, setEmail] = useState("");
  const [visible, setVisible] = useState(false);
  return (
    <form action={action} className="space-y-4" aria-busy={pending}>
      <div>
        <label htmlFor="email" className="field-label">Email</label>
        <input id="email" name="email" type="email" autoComplete="username" required maxLength={254}
          value={email} onChange={(event) => setEmail(event.target.value)} className="field" />
      </div>
      <div>
        <label htmlFor="password" className="field-label">Password</label>
        <div className="password-field">
          <input id="password" name="password" type={visible ? "text" : "password"} autoComplete="current-password" required maxLength={1024} />
          <button type="button" aria-controls="password" aria-pressed={visible}
            onClick={() => setVisible(!visible)}>{visible ? "Hide" : "Show"}</button>
        </div>
      </div>
      {state.error && <p role="alert" className="text-sm text-red-700">{state.error}</p>}
      <button className="primary-button w-full" type="submit" disabled={pending}>
        {pending ? "Signing in…" : "Sign in"}
      </button>
    </form>
  );
}
