-- Simulated JWT claims with actual database roles; not an Auth-server login.
begin;
do $$
declare u uuid; sid uuid; aid uuid; i integer:=0; r text; own_id uuid;
begin
 foreach r in array array['administrator','buyer','wholesale_supplier','commission_supplier'] loop
  i:=i+1; u:=gen_random_uuid();
  insert into auth.users(id,aud,role,email,email_confirmed_at) values(u,'authenticated','authenticated','fixture-'||u||'@example.invalid',now());
  sid:=gen_random_uuid();
  insert into auth.sessions(id,user_id,created_at) values(sid,u,clock_timestamp());
  insert into loxada_merch.account(auth_id,role,display_name) values(u,r,'Account '||i) returning id into aid;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'session_id',sid,'role','authenticated','is_anonymous',false)::text,true);
  execute 'set local role authenticated';
  if (select count(*) from public.account_access)<>1 or not exists(select 1 from public.account_access where id=aid and role=r) then raise exception 'own account policy failure %',r; end if;
  if has_schema_privilege(current_user,'loxada_merch','USAGE') then raise exception 'private schema visible'; end if;
  begin execute 'update public.account_access set role=''administrator'''; raise exception 'update granted' using errcode='ZX001'; exception when insufficient_privilege then null; end;
  execute 'reset role';
  update loxada_merch.account set active=false where id=aid;
  execute 'set local role authenticated';
  if exists(select 1 from public.account_access) then raise exception 'inactive account visible'; end if;
  execute 'reset role';
  update loxada_merch.account set active=true where id=aid;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'session_id',sid,'role','authenticated','is_anonymous',true)::text,true);
  execute 'set local role authenticated';
  if exists(select 1 from public.account_access) then raise exception 'anonymous JWT visible'; end if;
  execute 'reset role';
 end loop;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',gen_random_uuid(),'role','authenticated')::text,true);
 execute 'set local role authenticated';
 if exists(select 1 from public.account_access) then raise exception 'unprovisioned account visible'; end if;
 execute 'reset role';
 execute 'set local role anon';
 begin perform 1 from public.account_access; raise exception 'anon view granted' using errcode='ZX001'; exception when insufficient_privilege then null; end;
 execute 'reset role';
end $$;
select 'ME' as system,4 as tested_roles,'passed' as result;
rollback;
