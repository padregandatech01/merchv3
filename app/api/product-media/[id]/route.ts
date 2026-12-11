import {createClient} from "@/lib/supabase/server";
import {readCurrentAccount} from "@/lib/auth/account";
import {validImage} from "@/lib/business/image";
export const dynamic="force-dynamic";
export async function GET(_req:Request,{params}:{params:Promise<{id:string}>}){
 const {id}=await params;const fail=()=>new Response(null,{status:404,headers:{"Cache-Control":"private, no-store"}});
 if(!/^[0-9a-f-]{36}$/.test(id))return fail();
 try{
 const c=await createClient(true);const {data,error}=await c.auth.getUser();
 if(error||!data.user||data.user.is_anonymous||!data.user.email_confirmed_at||!await readCurrentAccount(c))return fail();
 const m=await c.rpc("merch_media_path",{p_id:id});if(m.error||!m.data?.path)return fail();
 const result=await c.storage.from("merch-product-media").download(m.data.path);if(result.error||!result.data||result.data.size>768000)return fail();
 const bytes=new Uint8Array(await result.data.arrayBuffer());if(!validImage(bytes,m.data.mime))return fail();
 return new Response(bytes,{headers:{"Content-Type":m.data.mime,"Content-Length":String(bytes.length),"Cache-Control":"private, no-store","X-Content-Type-Options":"nosniff","Content-Security-Policy":"default-src 'none'; sandbox","Cross-Origin-Resource-Policy":"same-origin"}});
 }catch{return fail();}
}