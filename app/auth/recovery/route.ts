import {NextRequest,NextResponse} from "next/server";
import {createClient} from "@/lib/supabase/server";
import {origin,recoveryCookie} from "@/lib/auth/enrollment-config";
export async function GET(request:NextRequest){
 const code=request.nextUrl.searchParams.get("code");let marker:string|null=null;
 try{
  if(code && request.cookies.get(recoveryCookie)?.value==="pending"){
   const client=await createClient();
   const flowId=request.nextUrl.searchParams.get("sb_flow_id");
   const {error}=await client.auth.exchangeCodeForSession(code,flowId?{flowId}:undefined);
   if(!error){const result=await client.auth.getClaims();const c=result.data?.claims;if(!result.error&&typeof c?.session_id==="string"&&typeof c.sub==="string")marker="session:"+c.session_id+":"+c.sub;}
  }
 }catch{}
 const response=NextResponse.redirect(origin+(marker?"/reset-password":"/auth/expired"),{headers:{"Cache-Control":"no-store","Referrer-Policy":"no-referrer"}});
 if(marker)response.cookies.set(recoveryCookie,marker,{httpOnly:true,secure:true,sameSite:"lax",path:"/",maxAge:600});
 else response.cookies.delete(recoveryCookie);
 return response;
}
