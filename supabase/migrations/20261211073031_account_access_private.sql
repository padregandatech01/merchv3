-- V3 account access, only the authenticated user's active local account.
create policy own_active_account on loxada_merch.account for select to authenticated
 using (auth_id=(select auth.uid()) and active and coalesce((select auth.jwt()->>'is_anonymous'),'false')='false');
-- No schema USAGE or write privileges; underlying column privileges needed for invoker view.
grant select(id,role,display_name) on loxada_merch.account to authenticated;
create view public.account_access with (security_invoker=true) as
 select id, role, display_name from loxada_merch.account;
revoke all on public.account_access from public,anon,authenticated,service_role;
grant select on public.account_access to authenticated;
notify pgrst, 'reload schema';
