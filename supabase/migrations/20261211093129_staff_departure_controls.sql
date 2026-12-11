-- Owner-operated staff departure/restoration; no public callable function.
create function loxada_enrollment.operator_set_staff_access(p_id uuid,p_active boolean) returns boolean
language plpgsql security definer set search_path=pg_catalog as $$
declare changed uuid;
begin
 if p_active is null then raise exception 'invalid access state'; end if;
 update loxada_merch.account set active=p_active,session_valid_after=clock_timestamp()
 where id=p_id and role in ('administrator') and active is distinct from p_active returning id into changed;
 if changed is null then return false; end if;
 if not p_active then
  with revoked as (update loxada_enrollment.invitation set state='revoked',resolved_at=clock_timestamp() where issued_by=changed and state='open' returning id)
  insert into loxada_enrollment.audit(action,account_id,invitation_id) select 'revoked',changed,id from revoked;
 end if;
 insert into loxada_enrollment.audit(action,account_id) values(case when p_active then 'restored' else 'restricted' end,changed);
 return true;
end $$;
revoke all on function loxada_enrollment.operator_set_staff_access(uuid,boolean) from public,anon,authenticated,service_role;
