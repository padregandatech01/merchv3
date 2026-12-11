
-- After-sales records and receiving inspection. Cases never move money or restore stock by themselves.
create table loxada_merch.customer_case(
 id uuid primary key,order_id uuid not null references loxada_merch.customer_order(id),buyer_id uuid not null references loxada_merch.account(id),
 reason text not null check(reason in ('missing','damaged','wrong_item','delivery','payment','other')),
 description text not null check(length(trim(description)) between 1 and 2000),
 state text not null default 'open' check(state in ('open','investigating','awaiting_customer','escalated','resolved')),
 created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp()
);
create table loxada_merch.case_message(
 id uuid primary key,case_id uuid not null references loxada_merch.customer_case(id),actor_id uuid not null references loxada_merch.account(id),
 body text not null check(length(trim(body)) between 1 and 2000),created_at timestamptz not null default clock_timestamp()
);
alter table loxada_merch.customer_case enable row level security;
alter table loxada_merch.case_message enable row level security;
revoke all on loxada_merch.customer_case,loxada_merch.case_message from public,anon,authenticated,service_role;
create index customer_case_buyer_idx on loxada_merch.customer_case(buyer_id,created_at desc);
create index case_message_case_idx on loxada_merch.case_message(case_id,created_at);
create function public.merch_cases() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,s.name,
 case when a.role='administrator' then ac.display_name end buyer,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id
 join loxada_merch.order_line l on l.order_id=c.order_id join loxada_merch.sku s on s.id=l.sku_id
 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $$;
revoke all on function public.merch_cases() from public,anon,authenticated,service_role;
grant execute on function public.merch_cases() to authenticated;
create function public.merch_case_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;c loxada_merch.customer_case;k uuid;result uuid;target text;msg text;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 k:=(p_data->>'key')::uuid;
 if p_action='open_case' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  perform 1 from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id;
  if not found then raise exception 'not authorized' using errcode='42501';end if;
  insert into loxada_merch.customer_case(id,order_id,buyer_id,reason,description) values(k,(p_data->>'id')::uuid,a.id,p_data->>'reason',trim(p_data->>'description')) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.customer_case where id=k and buyer_id=a.id and order_id=(p_data->>'id')::uuid and reason=p_data->>'reason' and description=trim(p_data->>'description');end if;
  if result is null then raise exception 'case key conflict';end if;return result;
 end if;
 select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and (a.role='administrator' or buyer_id=a.id) for update;
 if p_action='reply_case' then
  if c.state='resolved' then raise exception 'case resolved';end if;
  msg:=trim(p_data->>'message');
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.case_message where id=k and case_id=c.id and actor_id=a.id and body=msg;end if;
  if result is null then raise exception 'message key conflict';end if;
  update loxada_merch.customer_case set updated_at=clock_timestamp(),state=case when state='awaiting_customer' and a.role='buyer' then 'investigating' else state end where id=c.id;
  return result;
 elsif p_action='update_case' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  target:=p_data->>'state';msg:=trim(p_data->>'message');
  if c.state='resolved' then raise exception 'case resolved';end if;
  if target not in ('investigating','awaiting_customer','escalated','resolved') then raise exception 'invalid state';end if;
  -- Financial and physical remedy execution is deliberately not represented by a status change.
  if target='resolved' and (c.reason in ('payment','missing','damaged','wrong_item') or c.state='escalated') then raise exception 'independent remedy review required';end if;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg);
  update loxada_merch.customer_case set state=target,updated_at=clock_timestamp() where id=c.id;return c.id;
 else raise exception 'invalid action';end if;
end $$;
revoke all on function public.merch_case_command(text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_case_command(text,jsonb) to authenticated;
-- Scoped operational measures, not a warehouse/cube substitute. Money and physical fulfillment stay separate.
create function public.merch_operating_summary(p_start date,p_end date) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;from_at timestamptz;until_at timestamptz;result jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
 if p_start is null or p_end is null or p_end<p_start or p_end-p_start>1096 then raise exception 'invalid period';end if;
 from_at:=p_start::timestamp at time zone 'Asia/Manila';until_at:=(p_end+1)::timestamp at time zone 'Asia/Manila';
 if a.role='administrator' then
  select jsonb_build_object(
   'orders_accepted',(select count(*) from loxada_merch.customer_order where accepted_at>=from_at and accepted_at<until_at),
   'verified_cash_minor',(select coalesce(sum(signed_minor),0) from loxada_merch.money_event where verified_at>=from_at and verified_at<until_at),
   'fulfilled_items_minor',(select coalesce(sum(l.net_minor),0) from loxada_merch.order_line l join loxada_merch.shipment sh on sh.order_id=l.order_id where sh.delivered_at>=from_at and sh.delivered_at<until_at),
   'units_fulfilled',(select coalesce(sum(l.quantity),0) from loxada_merch.order_line l join loxada_merch.shipment sh on sh.order_id=l.order_id where sh.delivered_at>=from_at and sh.delivered_at<until_at),
   'accepted_supply_value_minor',(select coalesce(sum(r.quantity*c.unit_cost_minor),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where r.received_at>=from_at and r.received_at<until_at),
   'open_cases',(select count(*) from loxada_merch.customer_case where state<>'resolved'),
   'inventory_available_now',(select coalesce(sum(on_hand-reserved-allocated),0) from loxada_merch.stock)
  ) into result;
 else
  select jsonb_build_object(
   'units_accepted',(select coalesce(sum(r.quantity),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and r.received_at>=from_at and r.received_at<until_at),
   'accepted_supply_value_minor',(select coalesce(sum(r.quantity*c.unit_cost_minor),0) from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where c.supplier_id=a.id and r.received_at>=from_at and r.received_at<until_at),
   'units_outstanding_now',(select coalesce(sum(c.quantity-coalesce((select sum(r.quantity) from loxada_merch.receipt r where r.commitment_id=c.id),0)),0) from loxada_merch.supplier_commitment c where c.supplier_id=a.id)
  ) into result;
 end if;return result;
end $$;
revoke all on function public.merch_operating_summary(date,date) from public,anon,authenticated,service_role;
grant execute on function public.merch_operating_summary(date,date) to authenticated;
