"use client";
import Link from "next/link";
import {useSearchParams} from "next/navigation";
import {businessPrimaryNavigation,businessSection,businessGroup,businessContextNavigation} from "@/lib/business/navigation";
export default function BusinessNav({role}:{role:string}){
 const params=useSearchParams();const section=businessSection(role,params.get("section"));const group=businessGroup(role,section);
 const context=businessContextNavigation(role,section);
 return <div className="space-y-3"><nav aria-label="Primary business workspaces" className="flex flex-wrap gap-2">{Object.entries(businessPrimaryNavigation(role)).map(([id,label])=><Link key={id} href={id==="accounts"?"/account":"/account/business?section="+id} aria-current={group===id?"page":undefined} className={group===id?"primary-button":"secondary-button"}>{label}</Link>)}</nav>
 {Object.keys(context).length>0&&<nav aria-label="Workspace tasks" className="flex flex-wrap gap-x-4 gap-y-2 border-b pb-2">{Object.entries(context).map(([id,label])=><Link key={id} href={"/account/business?section="+id} aria-current={section===id?"page":undefined} className={section===id?"text-sm font-semibold underline underline-offset-4":"text-sm hover:underline"}>{label}</Link>)}</nav>}</div>;
}