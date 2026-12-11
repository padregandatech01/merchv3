begin;
do $$
declare au uuid:=gen_random_uuid(); sess uuid:=gen_random_uuid(); u uuid; us uuid; role_name text; inv jsonb; res jsonb; accountid uuid;
begin
 insert into auth.users(id,aud,role,email,email_confirmed_at) values(au,'authenticated','authenticated','manager-'||au||'@example.invalid',now());
 insert into auth.sessions(id,user_id,created_at) values(sess,au,clock_timestamp());
 perform loxada_enrollment.bootstrap_staff(au,'administrator','Department Administrator');
 foreach role_name in array array['buyer','wholesale_supplier','commission_supplier'] loop
  u:=gen_random_uuid(); us:=gen_random_uuid();
  insert into auth.users(id,aud,role,email,email_confirmed_at) values(u,'authenticated','authenticated','participant-'||u||'@example.invalid',now());
  insert into auth.sessions(id,user_id,created_at) values(us,u,clock_timestamp());
  perform set_config('request.jwt.claims',jsonb_build_object('sub',au,'session_id',sess,'role','authenticated')::text,true);
  execute 'set local role authenticated';
  inv:=public.enrollment_issue('participant-'||u||'@example.invalid',role_name,'');
  execute 'reset role';
  perform set_config('request.jwt.claims',jsonb_build_object('sub',u,'session_id',us,'role','authenticated')::text,true);
  execute 'set local role authenticated';
  res:=public.enrollment_resolve(inv->>'code',true,'Participant'); accountid:=(res->>'account_id')::uuid;
  if not exists(select 1 from public.account_access where id=accountid and role=role_name) then raise exception 'role enrollment failed %',role_name; end if;
  execute 'reset role';
 end loop;
end $$;
select 'ME' as system,3 as roles_enrolled,'passed' as result;
rollback;
