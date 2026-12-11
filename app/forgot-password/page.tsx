import Link from "next/link";import RecoveryForm from "@/app/components/recovery-form";
export default function Forgot(){return <main className="login-frame"><section className="login-card"><h1 className="mb-5 text-xl font-semibold">Forgot password</h1><RecoveryForm/><Link href="/" className="mt-5 block text-sm underline">Back to sign in</Link></section></main>;}
