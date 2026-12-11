import {canOperateIntegration} from "@/lib/integration/scope";
import Link from "next/link";
import {canManage} from "@/lib/auth/enrollment-config";
import { redirect } from "next/navigation";
import { getCurrentAccount } from "@/lib/auth/account";
import { signOut } from "@/app/actions/auth";
import { site } from "@/lib/site";

export const dynamic = "force-dynamic";

export default async function AccountPage() {
  const account = await getCurrentAccount();
  if (!account) redirect("/");
  return (
    <main className="account-frame">
      <header className="account-header">
        <div className="min-w-0">
          <p className="brand-mark">Loxada · {site.name}</p>
          <h1 className="mt-2 break-words text-lg font-semibold">{account.display_name}</h1>
          <p className="mt-1 text-sm text-neutral-600">{site.roles[account.role]}</p>
        </div>
        <form action={signOut}><button className="secondary-button" type="submit">Sign out</button></form>
      </header>
      <nav aria-label="Business operations" className="mt-4"><Link className="primary-button inline-block" href="/account/business">{account.role==="buyer"?"Shop":account.role==="administrator"?"Manage business":"Supply workspace"}</Link></nav>
      {canManage(account.role) && <nav aria-label="Account management" className="mt-4 flex flex-wrap gap-3"><Link className="secondary-button" href="/account/invitations">Invitations</Link><Link className="secondary-button" href="/account/access">Account access</Link></nav>}
      {canOperateIntegration(account.role) && <nav className="mt-3"><Link className="secondary-button" href="/account/connections">System connections</Link></nav>}
    </main>
  );
}
