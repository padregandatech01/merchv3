import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { origin } from "@/lib/auth/enrollment-config";
export async function GET(request:NextRequest){
 const code=request.nextUrl.searchParams.get("code");
 let success=false;
 try{if(code){const client=await createClient();const flowId=request.nextUrl.searchParams.get("sb_flow_id");const {error}=await client.auth.exchangeCodeForSession(code,flowId?{flowId}:undefined);success=!error;}}catch{}
 return NextResponse.redirect(origin+(success?"/join":"/auth/expired"),{headers:{"Cache-Control":"no-store","Referrer-Policy":"no-referrer"}});
}
