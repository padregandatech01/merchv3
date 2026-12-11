"use client";
import Link from "next/link";
import {useActionState,useEffect,useState} from "react";
import {businessCommand,type BusinessState} from "@/app/actions/business";
type Release={id:string;quantity:number;disposition:string;evidence:string;recorded_at:string};
type Lot={source_kind:"supply"|"return"|"recovery";source_id:string;name:string;code:string;initial_quantity:number;remaining_quantity:number;released_quantity:number;originated_at:string;source_evidence:string;history:Release[]};
const kind={supply:"Supplier delivery",return:"Customer return",recovery:"Recovered delivery"};
const date=(s:string)=>new Date(s).toLocaleString("en-PH",{timeZone:"Asia/Manila"});
function ReleaseForm({lot}:{lot:Lot}){
 const [state,dispatch,pending]=useActionState(businessCommand,{} as BusinessState),[key,setKey]=useState("");
 useEffect(()=>{if(state.notice)setKey("")},[state]);
 return <form action={dispatch} className="space-y-2 pt-2" onSubmit={e=>{if(!key){const k=crypto.randomUUID();(e.currentTarget.elements.namedItem("key") as HTMLInputElement).value=k;setKey(k)}}}>
 <input type="hidden" name="operation" value="quarantine_release"/><input type="hidden" name="id" value={lot.source_id}/><input type="hidden" name="reason" value={lot.source_kind}/><input type="hidden" name="key" value={key}/>
 <label className="block text-sm font-medium">Actual quantity removed<input name="quantity" className="field mt-1" type="number" min="1" max={lot.remaining_quantity} required/></label>
 <label className="block text-sm font-medium">Verified disposition<select name="disposition" className="field mt-1" required><option value="">Select disposition</option><option value="disposed">Disposed</option>{lot.source_kind==="supply"&&<option value="returned_to_supplier">Returned to supplier</option>}</select></label>
 <label className="block text-sm font-medium">Approved disposition and physical removal evidence<textarea name="evidence" className="field mt-1" required maxLength={500}/></label>
 <button className="primary-button" disabled={pending}>{pending?"Recording…":"Record removal"}</button>{state.error&&<p role="alert" className="text-sm text-red-700">{state.error}</p>}{state.notice&&<p role="status" className="text-sm text-green-800">Removal recorded.</p>}
 </form>;
}
export default function QuarantineWorkspace({data,closed,after}:{data:{rows:Lot[];next:string|null};closed:boolean;after:string}){
 const base="/account/business?section=quarantine"+(closed?"&closed=1":"");
 return <div className="space-y-3"><nav className="flex flex-wrap gap-2" aria-label="Quarantine state"><Link href="/account/business?section=quarantine" className={closed?"secondary-button":"primary-button"} aria-current={!closed?"page":undefined}>In quarantine</Link><Link href="/account/business?section=quarantine&closed=1" className={closed?"primary-button":"secondary-button"} aria-current={closed?"page":undefined}>Resolved custody</Link></nav>
 {!data.rows.length&&<p className="management-card">{closed?"No resolved quarantine records.":"No goods awaiting quarantine disposition."}</p>}
 {data.rows.map(lot=><section key={lot.source_kind+lot.source_id} className="management-card space-y-3"><h2 className="font-semibold">{lot.name} · {lot.code}</h2><p className="text-sm">{kind[lot.source_kind]} · {date(lot.originated_at)}</p><dl className="grid grid-cols-3 gap-2 text-sm"><div><dt>Quarantined initially</dt><dd className="font-semibold">{lot.initial_quantity}</dd></div><div><dt>Removed</dt><dd className="font-semibold">{lot.released_quantity}</dd></div><div><dt>Remaining</dt><dd className="font-semibold">{lot.remaining_quantity}</dd></div></dl><p className="text-sm whitespace-pre-wrap">{lot.source_evidence}</p>{lot.history.length>0&&<details><summary className="cursor-pointer text-sm font-medium">Recent custody removals</summary><div className="space-y-2 pt-2">{lot.history.map(h=><div key={h.id} className="border-b pb-2"><p className="text-sm font-medium">{h.quantity} · {h.disposition==="disposed"?"Disposed":"Returned to supplier"} · {date(h.recorded_at)}</p><p className="text-sm whitespace-pre-wrap">{h.evidence}</p></div>)}</div></details>}{lot.remaining_quantity>0&&<details className="border-t pt-2"><summary className="cursor-pointer font-medium text-sm">Record verified removal from quarantine</summary><ReleaseForm lot={lot}/></details>}</section>)}
 <div className="flex gap-2">{after&&<Link className="secondary-button" href={base}>First page</Link>}{data.next&&<Link className="secondary-button" href={base+"&after="+encodeURIComponent(data.next)}>Next page</Link>}</div></div>;
}
