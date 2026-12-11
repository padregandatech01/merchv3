"use client";
import {useActionState} from "react";
import {uploadMedia,type MediaState} from "@/app/actions/media";
export default function MediaUpload({sku}:{sku:string}){
 const [state,submit,pending]=useActionState(uploadMedia,{} as MediaState);
 return <form action={submit} className="space-y-2"><input type="hidden" name="sku" value={sku}/><label className="block text-sm">Image (JPEG, PNG or WebP, up to 750 KB)<input type="file" name="image" accept="image/jpeg,image/png,image/webp" required className="field mt-1"/></label><label className="block text-sm">Image description<input name="alt" required maxLength={200} className="field mt-1"/></label><label className="block text-sm">Asset usage evidence<input name="evidence" required maxLength={500} className="field mt-1"/></label><button className="secondary-button" disabled={pending}>{pending?"Uploading…":"Upload image"}</button>{state.error&&<p role="alert" className="text-sm">{state.error}</p>}{state.notice&&<p role="status" className="text-sm">{state.notice}</p>}</form>;
}