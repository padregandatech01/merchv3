"use client";
import {useActionState} from "react";
import {syncPeer,type SyncState} from "@/app/actions/integration";
export default function ConnectionForm({peer}:{peer?:string}){
 const [state,action,pending]=useActionState(syncPeer,{} as SyncState);
 return <form action={action} aria-busy={pending} className="space-y-1"><input type="hidden" name="operation" value={peer?"ping":"process"}/>{peer&&<input type="hidden" name="peer" value={peer}/>}
 <button className={peer?"secondary-button":"primary-button"} disabled={pending}>{pending?"Processing…":peer?"Check connection":"Process pending transfers"}</button>
 {state.error&&<p className="text-xs text-red-700" role="alert">{state.error}</p>}{state.notice&&<p className="text-xs" role="status">{state.notice}</p>}</form>;
}
