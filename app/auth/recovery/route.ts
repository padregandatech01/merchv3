import {NextRequest,NextResponse} from "next/server";
import {createClient} from "@/lib/supabase/server";
import {origin,recoveryCookie} from "@/lib/auth/enrollment-config";
export async function GET(request:NextRequest){
 const code=request.nextUrl.searchParams.get("code");let success=false;
 try{if(code){const client=await createClient();const {error}=await client.auth.exchangeCodeForSession(code);success=!error;}}catch{}
 const response=NextResponse.redirect(origin+(success?"/reset-password":"/auth/expired"),{headers:{"Cache-Control":"no-store","Referrer-Policy":"no-referrer"}});
 if(success)response.cookies.set(recoveryCookie,"verified",{httpOnly:true,secure:true,sameSite:"lax",path:"/",maxAge:600});
 else response.cookies.delete(recoveryCookie);
 return response;
}
