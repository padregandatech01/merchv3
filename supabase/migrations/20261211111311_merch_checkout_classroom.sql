
-- Explicit classroom payment boundary. Default disabled; never charge a real payment instrument.
create table loxada_merch.checkout_config(singleton boolean primary key default true check(singleton), classroom_enabled boolean not null default false);
insert into loxada_merch.checkout_config default values;
create table loxada_merch.shipping_rate(postal_code text primary key check(postal_code ~ '^[0-9]{4}$'),amount_minor bigint not null check(amount_minor between 0 and 1000000),enabled boolean not null default true);
alter table loxada_merch.checkout_config enable row level security;
alter table loxada_merch.shipping_rate enable row level security;
revoke all on loxada_merch.checkout_config,loxada_merch.shipping_rate from public,anon,authenticated,service_role;
create function public.merch_checkout_view() returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; enabled boolean; result jsonb;
begin
 a:=loxada_merch.workspace_actor();
 select classroom_enabled into enabled from loxada_merch.checkout_config where singleton;
 if a.role='administrator' then
  select jsonb_build_object('enabled',enabled,'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
  select jsonb_build_object('enabled',enabled,'quotes',coalesce(jsonb_agg(to_jsonb(x)),'[]')) into result from (select q.id,s.name,q.quantity,q.unit_minor,q.shipping_minor,q.quantity*q.unit_minor+q.shipping_minor total_minor,q.expires_at from loxada_merch.quote q join loxada_merch.offer o on o.id=q.offer_id join loxada_merch.sku s on s.id=o.sku_id where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x;
 else raise exception 'not authorized' using errcode='42501';end if;
 return result;
end $$;
revoke all on function public.merch_checkout_view() from public,anon,authenticated,service_role;
grant execute on function public.merch_checkout_view() to authenticated;
create function public.merch_checkout_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; o loxada_merch.offer; q loxada_merch.quote; co loxada_merch.customer_order; c loxada_merch.stock_claim; rate loxada_merch.shipping_rate; k uuid; n bigint; result uuid; enabled boolean; zip text; rec text; addr text; delivery jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if a.role='administrator' then
  if p_action='configure_checkout' then
   if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
   update loxada_merch.checkout_config set classroom_enabled=(p_data->>'enabled')::boolean where singleton;
   return a.id;
  elsif p_action='set_shipping' then
   zip:=trim(p_data->>'postal_code');n:=(p_data->>'cost')::bigint;
   insert into loxada_merch.shipping_rate(postal_code,amount_minor,enabled) values(zip,n,true) on conflict(postal_code) do update set amount_minor=excluded.amount_minor,enabled=true;
   return a.id;
  elsif p_action='disable_shipping' then
   update loxada_merch.shipping_rate set enabled=false where postal_code=p_data->>'postal_code';return a.id;
  else raise exception 'invalid action';end if;
 end if;
 if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='cancel_unpaid' then
  select * into strict co from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id for update;
  if co.state='expired' then return co.id;end if;
  if co.state<>'awaiting_payment' or exists(select 1 from loxada_merch.money_event where order_id=co.id) then raise exception 'cannot cancel';end if;
  -- Only an unpaid reservation can be released. Expire through the existing invariant-preserving command.
  update loxada_merch.customer_order set expires_at=least(expires_at,clock_timestamp()) where id=co.id;
  perform loxada_merch.expire_checkout(co.id);
  return co.id;
 end if;
 select classroom_enabled into enabled from loxada_merch.checkout_config where singleton for share;
 if not enabled or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'payment unavailable';end if;
 if p_action='prepare_quote' then
  k:=(p_data->>'key')::uuid;n:=(p_data->>'quantity')::bigint;
  zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
  if n not between 1 and 1000 or coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid delivery information';end if;
  delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
  select * into q from loxada_merch.quote where id=k;
  if found then
   if (q.buyer_id,q.offer_id,q.quantity,q.delivery_snapshot) is distinct from (a.id,(p_data->>'id')::uuid,n,delivery) then raise exception 'quote conflict';end if;return q.id;
  end if;
  select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp()) for share;
  select * into strict rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;
  if not exists(select 1 from loxada_merch.stock where sku_id=o.sku_id and on_hand-reserved-allocated>=n) then raise exception 'insufficient stock';end if;
  insert into loxada_merch.quote(id,buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at) values(k,a.id,o.id,n,o.unit_minor,rate.amount_minor,delivery,clock_timestamp()+interval '10 minutes') returning id into result;
  return result;
 elsif p_action='place_order' then
  k:=(p_data->>'id')::uuid;
  select * into strict q from loxada_merch.quote where id=k and buyer_id=a.id;
  select id into result from loxada_merch.customer_order where quote_id=k and buyer_id=a.id;
  if result is not null then return result;end if;
  if not exists(select 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled) then raise exception 'delivery no longer available';end if;
  return loxada_merch.accept_checkout(a.id,k,'quote:'||k);
 elsif p_action='classroom_payment' then
  select * into strict co from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id for update;
  return loxada_merch.confirm_sandbox_charge(co.id,'classroom-order:'||co.id,co.total_minor);
 else raise exception 'invalid action';end if;
end $$;
revoke all on function public.merch_checkout_command(text,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.merch_checkout_command(text,jsonb) to authenticated;
-- Operator can release expired reservations in bounded batches, without claiming payment success.
create function public.merch_expire_unpaid() returns integer language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account; r record; total integer:=0;
begin
 a:=loxada_merch.workspace_actor();
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 for r in select id from loxada_merch.customer_order where state='awaiting_payment' and expires_at<=clock_timestamp() order by expires_at limit 100 for update skip locked loop
  if loxada_merch.expire_checkout(r.id) then total:=total+1;end if;
 end loop;
 return total;
end $$;
revoke all on function public.merch_expire_unpaid() from public,anon,authenticated,service_role;
grant execute on function public.merch_expire_unpaid() to authenticated;
;
