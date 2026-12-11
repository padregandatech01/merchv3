"use client";
import {useEffect,useRef,useState,useTransition} from "react";
import {useRouter} from "next/navigation";
type Filters={q:string;category:string;min:string;max:string;franchise:string;size:string};
export default function CatalogFilters({initial,categories,franchises,sizes}:{initial:Filters;categories:string[];franchises:string[];sizes:string[]}){
 const router=useRouter();const [value,setValue]=useState(initial),[pending,startTransition]=useTransition();const timer=useRef<ReturnType<typeof setTimeout>|null>(null);
 useEffect(()=>{setValue(initial)},[initial.q,initial.category,initial.min,initial.max,initial.franchise,initial.size]); // URL back/forward restores selections.
 useEffect(()=>()=>{if(timer.current)clearTimeout(timer.current)},[]);
 function navigate(next:Filters){const query=new URLSearchParams({section:"catalog"});Object.entries(next).forEach(([k,v])=>{if(v)query.set(k,v)});startTransition(()=>router.replace("/account/business?"+query.toString(),{scroll:false}));}
 function change(k:keyof Filters,v:string,delay=false){const next={...value,[k]:v};setValue(next);if(timer.current)clearTimeout(timer.current);if(delay)timer.current=setTimeout(()=>navigate(next),250);else navigate(next);}
 return <form className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3" aria-label="Filter products" aria-busy={pending} onSubmit={e=>{e.preventDefault();if(timer.current)clearTimeout(timer.current);navigate(value)}}>
 <label className="text-sm">Search<input className="field mt-1" placeholder="Search products" maxLength={120} value={value.q} onChange={e=>change("q",e.target.value,true)}/></label>
 <label className="text-sm">Category<select className="field mt-1" value={value.category} onChange={e=>change("category",e.target.value)}><option value="">All categories</option>{categories.map(c=><option key={c}>{c}</option>)}</select></label>
 {franchises.length>0&&<label className="text-sm">Franchise<select className="field mt-1" value={value.franchise} onChange={e=>change("franchise",e.target.value)}><option value="">All franchises</option>{franchises.map(c=><option key={c}>{c}</option>)}</select></label>}
 {sizes.length>0&&<label className="text-sm">Size<select className="field mt-1" value={value.size} onChange={e=>change("size",e.target.value)}><option value="">All sizes</option>{sizes.map(c=><option key={c}>{c}</option>)}</select></label>}
 <label className="text-sm">Minimum price (₱)<input type="number" min="0" step="0.01" className="field mt-1" value={value.min} onChange={e=>change("min",e.target.value,true)}/></label>
 <label className="text-sm">Maximum price (₱)<input type="number" min="0" step="0.01" className="field mt-1" value={value.max} onChange={e=>change("max",e.target.value,true)}/></label>
 {(value.q||value.category||value.min||value.max||value.franchise||value.size)&&<button className="secondary-button justify-self-start" type="button" onClick={()=>{if(timer.current)clearTimeout(timer.current);const empty={q:"",category:"",min:"",max:"",franchise:"",size:""};setValue(empty);navigate(empty)}}>Clear filters</button>}
 {pending&&<p role="status" className="text-sm self-center">Updating products…</p>}
 </form>
}