"use server";
import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {validImage} from "@/lib/business/image";
import {revalidatePath} from "next/cache";
export type MediaState={notice?:string;error?:string};
export async function uploadMedia(_state:MediaState,form:FormData):Promise<MediaState>{
 try{
 const c=await createClient();const {data,error}=await c.auth.getUser();
 if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||(await readCurrentAccount(c))?.role!=="administrator")return {error:"Administrator access required."};
 const file=form.get("image"),sku=String(form.get("sku")??""),alt=String(form.get("alt")??"").trim(),evidence=String(form.get("evidence")??"").trim();
 if(!(file instanceof File)||!(/^[0-9a-f-]{36}$/.test(sku))||!alt||alt.length>200||!evidence||evidence.length>500||file.size>768000)return {error:"Choose an image up to 750 KB and complete the evidence fields."};
 const bytes=new Uint8Array(await file.arrayBuffer());
 if(!validImage(bytes,file.type))return {error:"Use a valid JPEG, PNG or WebP image."};
 const ext=file.type==="image/jpeg"?"jpg":file.type==="image/png"?"png":"webp",id=crypto.randomUUID(),path=sku+"/"+id+"."+ext;
 const up=await c.storage.from("merch-product-media").upload(path,file,{contentType:file.type,upsert:false,cacheControl:"0"});
 if(up.error)return {error:"Upload failed. Check file size and current access."};
 const attach=await c.rpc("merch_media_command",{p_action:"attach",p_data:{id,sku,path,mime:file.type,alt,evidence}});
 if(attach.error)return {error:"Image uploaded but was not attached. Contact an administrator to reconcile the unused upload."};
 revalidatePath("/account/business");return {notice:"Image attached as a draft. Review publication rights before publishing."};
 }catch{return {error:"Unable to upload image."};}
}