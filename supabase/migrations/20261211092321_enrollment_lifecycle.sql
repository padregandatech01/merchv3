-- V3 closed enrollment, private authorization boundary. No Auth admin keys.
create schema loxada_enrollment;
revoke all on schema loxada_enrollment from public,anon,authenticated,service_role;
grant usage on schema loxada_enrollment to anon,authenticated;
create table loxada_enrollment.invitation (
 id uuid primary key default gen_random_uuid(),
 email text not null check(email=lower(trim(email)) and length(email) between 3 and 254),
 role text not null check(role in ('buyer','wholesale_supplier','commission_supplier')),
 token_hash bytea not null unique check(octet_length(token_hash)=32),
 issued_by uuid not null references loxada_merch.account(id),
 message text not null default '' check(length(message)<=1000),
 issued_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null,
 state text not null default 'open' check(state in ('open','accepted','declined','revoked')),
 resolved_at timestamptz,
 resolved_auth_id uuid references auth.users(id),
 check(expires_at>issued_at),
 check((state='open' and resolved_at is null and resolved_auth_id is null) or (state<>'open' and resolved_at is not null))
);
create unique index open_recipient on loxada_enrollment.invitation(email) where state='open';
create table loxada_enrollment.audit (
 id bigint generated always as identity primary key,
 action text not null check(action in ('bootstrap','issued','accepted','declined','revoked','restricted','restored')),
 actor_account uuid references loxada_merch.account(id),
 account_id uuid references loxada_merch.account(id),
 invitation_id uuid references loxada_enrollment.invitation(id),
 recorded_at timestamptz not null default clock_timestamp()
);
alter table loxada_enrollment.invitation enable row level security;
alter table loxada_enrollment.audit enable row level security;
revoke all on all tables in schema loxada_enrollment from public,anon,authenticated,service_role;
revoke all on all sequences in schema loxada_enrollment from public,anon,authenticated,service_role;

-- Current provider session and verified email, not user-editable metadata.
create function loxada_enrollment.subject() returns uuid
language sql stable security definer set search_path=pg_catalog
as $$
 select u.id from auth.users u join auth.sessions s on s.user_id=u.id
 where u.id=auth.uid() and u.email_confirmed_at is not null and u.email is not null
 and not coalesce(u.is_anonymous,false)
 and (u.banned_until is null or u.banned_until<=statement_timestamp())
 and s.id::text=auth.jwt()->>'session_id'
 and (s.not_after is null or s.not_after>statement_timestamp())
 and coalesce(auth.jwt()->>'is_anonymous','false')='false'
$$;
-- Retain private table grants from checkpoint 02. Current provider session must exist.
drop policy own_active_account on loxada_merch.account;
create policy own_active_account on loxada_merch.account for select to authenticated
 using (active and auth_id=(select loxada_enrollment.subject()));

create function loxada_enrollment.manager() returns uuid
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid;
begin
 select id into a from loxada_merch.account where auth_id=loxada_enrollment.subject()
 and active and role='administrator' for update;
 if a is null then raise exception 'not authorized' using errcode='42501'; end if;
 return a;
end $$;

-- Operator-only bootstrap, never exposed through Data API.
create function loxada_enrollment.bootstrap_staff(p_auth uuid,p_role text,p_name text) returns uuid
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid;
begin
 if p_role not in ('administrator') or p_role is null or p_name is null or length(trim(p_name)) not between 1 and 120 then raise exception 'invalid staff scope'; end if;
 perform 1 from auth.users where id=p_auth and email_confirmed_at is not null and email is not null and not coalesce(is_anonymous,false) for update;
 if not found then raise exception 'verified provider identity required'; end if;
 insert into loxada_merch.account(auth_id,role,display_name) values(p_auth,p_role,trim(p_name)) returning id into a;
 insert into loxada_enrollment.audit(action,account_id) values('bootstrap',a);
 return a;
end $$;

create function loxada_enrollment.issue(p_email text,p_role text,p_message text) returns jsonb
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid; v_email text:=lower(trim(p_email)); code text; iid uuid; expires timestamptz;
begin
 a:=loxada_enrollment.manager();
 if v_email is null or length(v_email)>254 or v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or p_role is null or p_role not in ('buyer','wholesale_supplier','commission_supplier') or length(coalesce(p_message,''))>1000 then raise exception 'invalid invitation'; end if;
 perform pg_advisory_xact_lock(hashtextextended(v_email,0));
 if exists(select 1 from loxada_merch.account a join auth.users u on u.id=a.auth_id where lower(u.email)=v_email) then raise exception 'account already exists'; end if;
 -- Expired invitations may be replaced; revoke old unresolved codes atomically.
 with revoked as (update loxada_enrollment.invitation set state='revoked',resolved_at=clock_timestamp()
 where email=v_email and state='open' returning id)
 insert into loxada_enrollment.audit(action,actor_account,invitation_id) select 'revoked',a,id from revoked;
 code:=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-','');
 expires:=clock_timestamp()+interval '7 days';
 insert into loxada_enrollment.invitation(email,role,token_hash,issued_by,message,expires_at)
 values(v_email,p_role,sha256(convert_to(code,'UTF8')),a,coalesce(p_message,''),expires) returning id into iid;
 insert into loxada_enrollment.audit(action,actor_account,invitation_id) values('issued',a,iid);
 return jsonb_build_object('id',iid,'code',code,'expires_at',expires);
end $$;
-- Capability check only: no email/account enumeration without a high entropy code.
create function loxada_enrollment.preflight(p_email text,p_code text) returns boolean
language sql stable security definer set search_path=pg_catalog
as $$
 select coalesce(p_code ~ '^[0-9a-f]{64}$' and exists(
 select 1 from loxada_enrollment.invitation where token_hash=sha256(convert_to(p_code,'UTF8'))
 and email=lower(trim(p_email)) and state='open' and expires_at>statement_timestamp()),false)
$$;
create function loxada_enrollment.preview(p_code text) returns jsonb
language plpgsql security definer set search_path=pg_catalog
as $$
declare u uuid:=loxada_enrollment.subject(); i loxada_enrollment.invitation%rowtype;
begin
 if u is null or p_code is null or p_code !~ '^[0-9a-f]{64}$' then raise exception 'invitation unavailable' using errcode='42501'; end if;
 select i0.* into i from loxada_enrollment.invitation i0 join auth.users au on lower(au.email)=i0.email where au.id=u and i0.token_hash=sha256(convert_to(p_code,'UTF8')) and i0.state='open' and i0.expires_at>clock_timestamp();
 if not found then raise exception 'invitation unavailable' using errcode='42501'; end if;
 return jsonb_build_object('role',i.role,'message',i.message,'expires_at',i.expires_at);
end $$;
create function loxada_enrollment.resolve(p_code text,p_accept boolean,p_name text) returns jsonb
language plpgsql security definer set search_path=pg_catalog
as $$
declare u uuid:=loxada_enrollment.subject(); v_email text; i loxada_enrollment.invitation%rowtype; a uuid;
begin
 if u is null or p_code is null or p_code !~ '^[0-9a-f]{64}$' or p_accept is null then raise exception 'invitation unavailable' using errcode='42501'; end if;
 select lower(email) into v_email from auth.users where id=u and email_confirmed_at is not null for update;
 perform pg_advisory_xact_lock(hashtextextended(v_email,0));
 select * into i from loxada_enrollment.invitation where token_hash=sha256(convert_to(p_code,'UTF8')) and email=v_email for update;
 if not found then raise exception 'invitation unavailable' using errcode='42501'; end if;
 if i.state='accepted' and i.resolved_auth_id=u and p_accept then
   select id into a from loxada_merch.account where auth_id=u and active and role=i.role;
   if a is not null then return jsonb_build_object('state','accepted','account_id',a); end if;
 end if;
 if i.state='declined' and i.resolved_auth_id=u and not p_accept then return jsonb_build_object('state','declined'); end if;
 if i.state<>'open' or i.expires_at<=clock_timestamp() then raise exception 'invitation unavailable' using errcode='42501'; end if;
 if not p_accept then
  update loxada_enrollment.invitation set state='declined',resolved_at=clock_timestamp(),resolved_auth_id=u where id=i.id;
  insert into loxada_enrollment.audit(action,invitation_id) values('declined',i.id);
  return jsonb_build_object('state','declined');
 end if;
 if p_name is null or length(trim(p_name)) not between 1 and 120 then raise exception 'invalid display name'; end if;
 if exists(select 1 from loxada_merch.account where auth_id=u) then raise exception 'account already exists'; end if;
 insert into loxada_merch.account(auth_id,role,display_name) values(u,i.role,trim(p_name)) returning id into a;
 update loxada_enrollment.invitation set state='accepted',resolved_at=clock_timestamp(),resolved_auth_id=u where id=i.id;
 insert into loxada_enrollment.audit(action,actor_account,account_id,invitation_id) values('accepted',a,a,i.id);
 return jsonb_build_object('state','accepted','account_id',a);
end $$;
create function loxada_enrollment.revoke_invitation(p_id uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid:=loxada_enrollment.manager(); changed uuid;
begin
 update loxada_enrollment.invitation set state='revoked',resolved_at=clock_timestamp() where id=p_id and state='open' returning id into changed;
 if changed is null then return false; end if;
 insert into loxada_enrollment.audit(action,actor_account,invitation_id) values('revoked',a,changed);
 return true;
end $$;
create function loxada_enrollment.set_access(p_id uuid,p_active boolean) returns boolean
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid:=loxada_enrollment.manager(); changed uuid;
begin
 if p_active is null or p_id=a then raise exception 'not authorized' using errcode='42501'; end if;
 update loxada_merch.account set active=p_active where id=p_id and role in ('buyer','wholesale_supplier','commission_supplier') and active is distinct from p_active returning id into changed;
 if changed is null then return false; end if;
 insert into loxada_enrollment.audit(action,actor_account,account_id) values(case when p_active then 'restored' else 'restricted' end,a,changed);
 return true;
end $$;
create function loxada_enrollment.list_invites() returns jsonb
language plpgsql security definer set search_path=pg_catalog
as $$
begin
 perform loxada_enrollment.manager();
 return coalesce((select jsonb_agg(to_jsonb(t) order by t.issued_at desc) from
 (select id,email,role,case when state='open' and expires_at<=clock_timestamp() then 'expired' else state end as state,issued_at,expires_at from loxada_enrollment.invitation order by issued_at desc limit 100)t),'[]'::jsonb);
end $$;
create function loxada_enrollment.list_accounts() returns jsonb
language plpgsql security definer set search_path=pg_catalog
as $$
begin
 perform loxada_enrollment.manager();
 return coalesce((select jsonb_agg(to_jsonb(t) order by t.display_name,t.id) from
 (select id,display_name,role,active from loxada_merch.account where role in ('buyer','wholesale_supplier','commission_supplier') order by display_name,id limit 100)t),'[]'::jsonb);
end $$;

-- Public wrappers use invoker privileges. Only narrow private functions are granted.
create function public.enrollment_preflight(p_email text,p_code text) returns boolean language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.preflight(p_email,p_code)$$;
create function public.enrollment_preview(p_code text) returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.preview(p_code)$$;
create function public.enrollment_resolve(p_code text,p_accept boolean,p_name text) returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.resolve(p_code,p_accept,p_name)$$;
create function public.enrollment_issue(p_email text,p_role text,p_message text) returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.issue(p_email,p_role,p_message)$$;
create function public.enrollment_revoke(p_id uuid) returns boolean language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.revoke_invitation(p_id)$$;
create function public.enrollment_set_access(p_id uuid,p_active boolean) returns boolean language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.set_access(p_id,p_active)$$;
create function public.enrollment_list_invites() returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.list_invites()$$;
create function public.enrollment_list_accounts() returns jsonb language sql security invoker set search_path=pg_catalog as $$select loxada_enrollment.list_accounts()$$;
revoke all on all functions in schema loxada_enrollment from public,anon,authenticated,service_role;
grant execute on function loxada_enrollment.preflight(text,text) to anon,authenticated;
grant execute on function loxada_enrollment.subject(),loxada_enrollment.preview(text),loxada_enrollment.resolve(text,boolean,text),loxada_enrollment.issue(text,text,text),loxada_enrollment.revoke_invitation(uuid),loxada_enrollment.set_access(uuid,boolean),loxada_enrollment.list_invites(),loxada_enrollment.list_accounts() to authenticated;
do $$ declare f record; begin
 for f in select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 'enrollment\_%' escape '\' loop
 execute format('revoke all on function %s from public,anon,authenticated,service_role',f.signature);
 execute format('grant execute on function %s to authenticated',f.signature);
 end loop;
end $$;
grant execute on function public.enrollment_preflight(text,text) to anon;
notify pgrst,'reload schema';

alter table loxada_merch.account add column session_valid_after timestamptz not null default '-infinity';
create or replace function loxada_enrollment.subject() returns uuid
language sql stable security definer set search_path=pg_catalog
as $$
 select u.id from auth.users u join auth.sessions s on s.user_id=u.id
 where u.id=auth.uid() and u.email_confirmed_at is not null and u.email is not null
 and not coalesce(u.is_anonymous,false)
 and (u.banned_until is null or u.banned_until<=statement_timestamp())
 and s.id::text=auth.jwt()->>'session_id'
 and (s.not_after is null or s.not_after>statement_timestamp())
 and coalesce(auth.jwt()->>'is_anonymous','false')='false'
 and not exists(select 1 from loxada_merch.account a where a.auth_id=u.id and (not a.active or coalesce(s.created_at,'-infinity'::timestamptz)<a.session_valid_after))
$$;

create or replace function loxada_enrollment.set_access(p_id uuid,p_active boolean) returns boolean
language plpgsql security definer set search_path=pg_catalog
as $$
declare a uuid:=loxada_enrollment.manager(); changed uuid;
begin
 if p_active is null or p_id=a then raise exception 'not authorized' using errcode='42501'; end if;
 update loxada_merch.account set active=p_active,session_valid_after=clock_timestamp() where id=p_id and role in ('buyer','wholesale_supplier','commission_supplier') and active is distinct from p_active returning id into changed;
 if changed is null then return false; end if;
 insert into loxada_enrollment.audit(action,actor_account,account_id) values(case when p_active then 'restored' else 'restricted' end,a,changed);
 return true;
end $$;

