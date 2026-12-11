CREATE OR REPLACE FUNCTION loxada_merch.expire_checkout(p_order uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;op payment_operation;
begin
 select * into strict o from customer_order where id=p_order for update;
 if o.state<>'awaiting_payment' or o.expires_at>clock_timestamp() then return false;end if;
 select * into strict op from payment_operation where order_id=p_order for update;
 if op.state<>'requested' or op.provider_account_key<>'classroom-sandbox' or op.money_event_id is not null or exists(select 1 from money_event where order_id=p_order) or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then return false;end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'reserved' then raise exception 'claim inconsistent';end if;
  update stock set reserved=reserved-c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='released' where order_id=p_order;
 update payment_operation set state='cancelled',resolved_at=clock_timestamp() where id=op.id;
 update customer_order set state='expired' where id=p_order;
 return true;
end$function$;
create table loxada_merch.recovery_run(id bigint generated always as identity primary key,started_at timestamptz not null default clock_timestamp(),finished_at timestamptz,expired_count integer not null default 0,queued_count integer not null default 0,failed_count integer not null default 0,skipped_count integer not null default 0);
create table loxada_merch.recovery_issue(order_id uuid primary key references loxada_merch.customer_order(id),last_sqlstate text not null,attempts integer not null default 1,last_seen timestamptz not null default clock_timestamp(),retry_after timestamptz not null);
alter table loxada_merch.recovery_run enable row level security;
alter table loxada_merch.recovery_issue enable row level security;
revoke all on loxada_merch.recovery_run,loxada_merch.recovery_issue from public,anon,authenticated,service_role;
create function loxada_merch.run_local_recovery() returns jsonb language plpgsql set search_path=pg_catalog as $$
declare k bigint;r record;n int:=0;q int:=0;f int:=0;sk int:=0;err text;
begin
 if not pg_try_advisory_xact_lock(706194513) then return jsonb_build_object('status','busy');end if;
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'wrong environment';end if;
 insert into loxada_merch.recovery_run default values returning id into k;
 for r in select o.id from loxada_merch.customer_order o join loxada_merch.payment_operation op on op.order_id=o.id left join loxada_merch.recovery_issue i on i.order_id=o.id where o.state='awaiting_payment' and o.expires_at<=clock_timestamp() and op.state='requested' and op.provider_account_key='classroom-sandbox' and op.money_event_id is null and not exists(select 1 from loxada_merch.money_event m where m.order_id=o.id) and (i.retry_after is null or (i.retry_after<=clock_timestamp() and i.attempts<5)) order by o.expires_at,o.id limit 25 for update of o skip locked loop
 begin
 if loxada_merch.expire_checkout(r.id) then n:=n+1;else sk:=sk+1;end if;
 delete from loxada_merch.recovery_issue where order_id=r.id;
 exception when others then
 get stacked diagnostics err=returned_sqlstate;f:=f+1;
 insert into loxada_merch.recovery_issue(order_id,last_sqlstate,retry_after) values(r.id,err,clock_timestamp()+interval '15 minutes') on conflict(order_id) do update set last_sqlstate=excluded.last_sqlstate,attempts=recovery_issue.attempts+1,last_seen=clock_timestamp(),retry_after=clock_timestamp()+make_interval(mins=>least(60,15*(recovery_issue.attempts+1)));
 end;
 end loop;
 begin q:=loxada_link.queue_outbox(25);exception when others then f:=f+1;end;
 update loxada_merch.recovery_run set finished_at=clock_timestamp(),expired_count=n,queued_count=q,failed_count=f,skipped_count=sk where id=k;
 -- Bounded operational telemetry retention; issues remain until resolved.
 delete from loxada_merch.recovery_run where id in(select id from loxada_merch.recovery_run where started_at<clock_timestamp()-interval '14 days' order by id limit 500);
 return jsonb_build_object('status','completed','expired',n,'queued',q,'failed',f,'skipped',sk);
end$$;
revoke all on function loxada_merch.run_local_recovery() from public,anon,authenticated,service_role;
create function public.merch_recovery_status() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 return jsonb_build_object('latest',(select to_jsonb(r) from loxada_merch.recovery_run r order by id desc limit 1),'issues',coalesce((select jsonb_agg(to_jsonb(i) order by last_seen desc) from (select * from loxada_merch.recovery_issue order by last_seen desc limit 50)i),'[]'),'uncertain_payments',(select count(*) from loxada_merch.payment_operation where state not in('requested','confirmed','cancelled')));
end$$;
revoke all on function public.merch_recovery_status() from public,anon,service_role;
grant execute on function public.merch_recovery_status() to authenticated;;
