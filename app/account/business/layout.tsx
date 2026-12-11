import type {ReactNode} from "react";
import {Suspense} from "react";
import Link from "next/link";
import {redirect} from "next/navigation";
import {getCurrentAccount} from "@/lib/auth/account";
import {signOut} from "@/app/actions/auth";
import BusinessNav from "@/app/components/business-nav";
import {site} from "@/lib/site";
export default async function BusinessLayout({children}:{children:ReactNode}){
 const account=await getCurrentAccount();if(!account)redirect("/");
 return <main className="account-frame space-y-4"><header className="flex flex-wrap items-center justify-between gap-3"><div className="min-w-0"><p className="brand-mark">Loxada · Merchandise</p><p className="font-semibold break-words">{account.display_name}</p><p className="text-sm text-neutral-600">{site.roles[account.role]}</p></div><div className="flex flex-wrap gap-2">{account.role!=="administrator"&&<Link className="secondary-button" href="/account">Account</Link>}<form action={signOut}><button className="secondary-button">Sign out</button></form></div></header><Suspense fallback={<div aria-hidden="true" className="skeleton h-10 w-full"/>}><BusinessNav role={account.role}/></Suspense>{children}</main>;
}