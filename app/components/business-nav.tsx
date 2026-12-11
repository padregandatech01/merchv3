"use client";
import Link from "next/link";
import {useSearchParams} from "next/navigation";
import {businessNavigation,businessSection} from "@/lib/business/navigation";
export default function BusinessNav({role}:{role:string}){
 const params=useSearchParams();const section=businessSection(role,params.get("section"));
 return <nav aria-label="Business operations" className="flex flex-wrap gap-2">{Object.entries(businessNavigation(role)).map(([id,label])=><Link key={id} href={"/account/business?section="+id} aria-current={section===id?"page":undefined} className={section===id?"primary-button":"secondary-button"}>{label}</Link>)}</nav>;
}