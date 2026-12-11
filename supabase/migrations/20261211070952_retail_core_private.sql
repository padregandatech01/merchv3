-- Clean-room Merchandise V3: private first retail transaction slice.
-- Apply only to verified new merchv3DB. No grants to runtime/browser yet.
create schema loxada_merch;
revoke all on schema loxada_merch from public, anon, authenticated, service_role;
create table loxada_merch.account (
 id uuid primary key default gen_random_uuid(), auth_id uuid not null unique references auth.users(id),
 role text not null check(role in ('administrator','buyer','wholesale_supplier','commission_supplier')),
 display_name text not null check(length(trim(display_name))>0), active boolean not null default true
);
create table loxada_merch.sku (
 id uuid primary key default gen_random_uuid(), code text not null unique, name text not null check(length(trim(name))>0)
);
create table loxada_merch.authority_evidence (
 id uuid primary key, supplier_id uuid not null references loxada_merch.account(id), sku_id uuid not null references loxada_merch.sku(id), quantity bigint not null check(quantity>0), unit_cost_minor bigint not null check(unit_cost_minor>0), amount_minor bigint not null check(amount_minor=quantity*unit_cost_minor),
 currency text not null check(currency='PHP'), evidence_hash text not null check(evidence_hash ~ '^[0-9a-f]{64}$'),
 expires_at timestamptz not null
);
-- Only a future authenticated HQ consumer may provision authority evidence. No public/runtime grants.
create table loxada_merch.supplier_commitment (
 id uuid primary key default gen_random_uuid(), supplier_id uuid not null references loxada_merch.account(id),
 sku_id uuid not null references loxada_merch.sku(id), authority_id uuid not null unique references loxada_merch.authority_evidence(id),
 quantity bigint not null check(quantity>0), unit_cost_minor bigint not null check(unit_cost_minor>0),
 bound_at timestamptz not null default now()
);
create table loxada_merch.stock (
 sku_id uuid primary key references loxada_merch.sku(id), on_hand bigint not null default 0 check(on_hand>=0),
 reserved bigint not null default 0 check(reserved>=0), allocated bigint not null default 0 check(allocated>=0),
 check(reserved+allocated<=on_hand)
);
create table loxada_merch.receipt (
 id uuid primary key default gen_random_uuid(), commitment_id uuid not null references loxada_merch.supplier_commitment(id),
 operation_key text not null unique, quantity bigint not null check(quantity>0), accepted_by uuid not null references loxada_merch.account(id),
 received_at timestamptz not null default now()
);
create table loxada_merch.offer (
 id uuid primary key default gen_random_uuid(), sku_id uuid not null references loxada_merch.sku(id),
 unit_minor bigint not null check(unit_minor>0), currency text not null check(currency='PHP'),
 effective_from timestamptz not null, effective_to timestamptz, check(effective_to is null or effective_to>effective_from)
);
create unique index one_open_offer on loxada_merch.offer(sku_id) where effective_to is null;
create table loxada_merch.quote (
 id uuid primary key default gen_random_uuid(), buyer_id uuid not null references loxada_merch.account(id),
 offer_id uuid not null references loxada_merch.offer(id), quantity bigint not null check(quantity>0),
 unit_minor bigint not null check(unit_minor>0), shipping_minor bigint not null check(shipping_minor>=0),
 delivery_snapshot jsonb not null check(jsonb_typeof(delivery_snapshot)='object' and delivery_snapshot ?& array['recipient','address','postal_code']),
 expires_at timestamptz not null
);
create table loxada_merch.customer_order (
 id uuid primary key default gen_random_uuid(), quote_id uuid not null unique references loxada_merch.quote(id),
 buyer_id uuid not null references loxada_merch.account(id), operation_key text not null, accepted_at timestamptz not null default now(),
 expires_at timestamptz not null, shipping_minor bigint not null check(shipping_minor>=0),
 total_minor bigint not null check(total_minor>0), currency text not null check(currency='PHP'),
 delivery_snapshot jsonb not null, state text not null check(state in ('awaiting_payment','paid','dispatched','delivered','expired')),
 unique(buyer_id,operation_key)
);
-- First slice one SKU per order. Expand before general multi-line checkout.
create table loxada_merch.order_line (
 id uuid primary key default gen_random_uuid(), order_id uuid not null unique references loxada_merch.customer_order(id),
 sku_id uuid not null references loxada_merch.sku(id), offer_id uuid not null references loxada_merch.offer(id),
 quantity bigint not null check(quantity>0), unit_minor bigint not null check(unit_minor>0),
 net_minor bigint generated always as (quantity*unit_minor) stored
);
create table loxada_merch.stock_claim (
 order_id uuid primary key references loxada_merch.customer_order(id), sku_id uuid not null references loxada_merch.sku(id),
 quantity bigint not null check(quantity>0), state text not null check(state in ('reserved','allocated','released','consumed'))
);
create table loxada_merch.obligation (
 id uuid primary key default gen_random_uuid(), order_id uuid not null references loxada_merch.customer_order(id),
 kind text not null check(kind in ('item','shipping')), amount_minor bigint not null check(amount_minor>0), unique(order_id,kind)
);
create table loxada_merch.money_event (
 id uuid primary key default gen_random_uuid(), provider_account_key text not null check(provider_account_key='classroom-sandbox'),
 provider_effect_id text not null, order_id uuid not null references loxada_merch.customer_order(id),
 signed_minor bigint not null check(signed_minor>0), currency text not null check(currency='PHP'), verified_at timestamptz not null default now(),
 unique(provider_account_key,provider_effect_id), unique(order_id)
);
create table loxada_merch.money_allocation (
 event_id uuid not null references loxada_merch.money_event(id), obligation_id uuid not null references loxada_merch.obligation(id),
 amount_minor bigint not null check(amount_minor>0), primary key(event_id,obligation_id)
);
create table loxada_merch.shipment (
 id uuid primary key default gen_random_uuid(), order_id uuid not null unique references loxada_merch.customer_order(id),
 dispatch_evidence text not null check(length(trim(dispatch_evidence))>0), dispatched_by uuid not null references loxada_merch.account(id),
 dispatched_at timestamptz not null default now(), delivery_evidence text, delivered_by uuid references loxada_merch.account(id), delivered_at timestamptz,
 check((delivered_at is null and delivered_by is null and delivery_evidence is null) or (delivered_at is not null and delivered_by is not null and length(trim(delivery_evidence))>0))
);
create table loxada_merch.stock_movement (
 id uuid primary key default gen_random_uuid(), sku_id uuid not null references loxada_merch.sku(id),
 receipt_id uuid unique references loxada_merch.receipt(id), shipment_id uuid unique references loxada_merch.shipment(id),
 delta bigint not null check(delta<>0), recorded_at timestamptz not null default now(),
 check((receipt_id is not null and shipment_id is null and delta>0) or (shipment_id is not null and receipt_id is null and delta<0))
);
create table loxada_merch.outbox (
 event_id uuid primary key default gen_random_uuid(), event_type text not null check(event_type in ('order.line.accepted','sale.line.fulfilled','money.verified')),
 entity_type text not null, entity_id uuid not null, effect_key text not null unique,
 occurred_at timestamptz not null default now(), recorded_at timestamptz not null default now(), payload jsonb not null,
 check(jsonb_typeof(payload)='object')
);
create table loxada_merch.outbox_disposition (
 event_id uuid not null references loxada_merch.outbox(event_id), consumer text not null check(consumer='hq_dw'),
 state text not null check(state in ('staged','applied','quarantined')), receipt_key text not null, updated_at timestamptz not null default now(),
 primary key(event_id,consumer)
);
create index receipt_commitment_idx on loxada_merch.receipt(commitment_id);
create index quote_buyer_idx on loxada_merch.quote(buyer_id);
create index order_buyer_idx on loxada_merch.customer_order(buyer_id);
create index outbox_recorded_idx on loxada_merch.outbox(recorded_at,event_id);
create function loxada_merch.require_actor(p_actor uuid,p_role text) returns void
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
begin
 perform 1 from loxada_merch.account where id=p_actor and role=p_role and active for update;
 if not found then raise exception 'actor not eligible' using errcode='42501'; end if;
end $$;
create function loxada_merch.bind_commitment(p_actor uuid,p_authority uuid,p_sku uuid,p_quantity bigint,p_cost bigint) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare a loxada_merch.authority_evidence%rowtype; c loxada_merch.supplier_commitment%rowtype; result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict a from loxada_merch.authority_evidence where id=p_authority for update;
 select * into c from loxada_merch.supplier_commitment where authority_id=p_authority;
 if found then
  if (c.sku_id,c.quantity,c.unit_cost_minor) is distinct from (p_sku,p_quantity,p_cost) then raise exception 'authority reused with different terms'; end if;
  return c.id;
 end if;
 if a.expires_at<=clock_timestamp() or p_quantity<=0 or p_cost<=0 or p_quantity*p_cost<>a.amount_minor or (p_sku,p_quantity,p_cost) is distinct from (a.sku_id,a.quantity,a.unit_cost_minor) then raise exception 'authority scope invalid'; end if;
 perform 1 from loxada_merch.account where id=a.supplier_id and active and role in ('wholesale_supplier','commission_supplier') for update;
 if not found then raise exception 'supplier not eligible'; end if;
 insert into loxada_merch.supplier_commitment(supplier_id,sku_id,authority_id,quantity,unit_cost_minor) values(a.supplier_id,p_sku,p_authority,p_quantity,p_cost) returning id into result;
 return result;
end $$;
create function loxada_merch.accept_receipt(p_actor uuid,p_commitment uuid,p_key text,p_qty bigint) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare c loxada_merch.supplier_commitment%rowtype; r loxada_merch.receipt%rowtype; result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict c from loxada_merch.supplier_commitment where id=p_commitment for update;
 select * into r from loxada_merch.receipt where operation_key=p_key;
 if found then
  if (r.commitment_id,r.quantity,r.accepted_by) is distinct from (p_commitment,p_qty,p_actor) then raise exception 'receipt key conflict'; end if;
  return r.id;
 end if;
 if p_qty<=0 or p_qty+(select coalesce(sum(quantity),0) from loxada_merch.receipt where commitment_id=p_commitment)>c.quantity then raise exception 'receipt exceeds commitment'; end if;
 insert into loxada_merch.receipt(commitment_id,operation_key,quantity,accepted_by) values(p_commitment,p_key,p_qty,p_actor) returning id into result;
 insert into loxada_merch.stock(sku_id,on_hand) values(c.sku_id,p_qty) on conflict(sku_id) do update set on_hand=stock.on_hand+excluded.on_hand;
 insert into loxada_merch.stock_movement(sku_id,receipt_id,delta) values(c.sku_id,result,p_qty);
 return result;
end $$;
create function loxada_merch.accept_checkout(p_actor uuid,p_quote uuid,p_key text) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare q loxada_merch.quote%rowtype; o loxada_merch.offer%rowtype; existing loxada_merch.customer_order%rowtype; result uuid; line_id uuid; net bigint;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key))=0 or length(p_key)>128 then raise exception 'invalid operation key'; end if;
 select * into existing from loxada_merch.customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then
  if existing.quote_id<>p_quote then raise exception 'checkout key conflict'; end if;
  return existing.id;
 end if;
 select * into strict q from loxada_merch.quote where id=p_quote and buyer_id=p_actor for update;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired'; end if;
 select * into strict o from loxada_merch.offer where id=q.offer_id for share;
 if o.unit_minor<>q.unit_minor or o.effective_from>clock_timestamp() or (o.effective_to is not null and o.effective_to<=clock_timestamp()) then raise exception 'offer changed'; end if;
 update loxada_merch.stock set reserved=reserved+q.quantity where sku_id=o.sku_id and on_hand-reserved-allocated>=q.quantity;
 if not found then raise exception 'insufficient stock'; end if;
 net:=q.quantity*q.unit_minor;
 insert into loxada_merch.customer_order(quote_id,buyer_id,operation_key,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state)
 values(q.id,p_actor,p_key,clock_timestamp()+interval '15 minutes',q.shipping_minor,net+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment') returning id into result;
 insert into loxada_merch.order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,o.sku_id,o.id,q.quantity,q.unit_minor) returning id into line_id;
 insert into loxada_merch.stock_claim values(result,o.sku_id,q.quantity,'reserved');
 insert into loxada_merch.obligation(order_id,kind,amount_minor) values(result,'item',net);
 if q.shipping_minor>0 then insert into loxada_merch.obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor); end if;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,
 jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',o.sku_id::text,'offer_version_id',o.id::text,'quantity',q.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 return result;
end $$;
-- Trusted sandbox confirmation only; actual provider verification and durable unknown-outcome handling are not implemented.
create function loxada_merch.confirm_sandbox_charge(p_order uuid,p_effect text,p_amount bigint) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare o loxada_merch.customer_order%rowtype; c loxada_merch.stock_claim%rowtype; m loxada_merch.money_event%rowtype; result uuid;
begin
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into m from loxada_merch.money_event where provider_account_key='classroom-sandbox' and provider_effect_id=p_effect;
 if found then
  if (m.order_id,m.signed_minor) is distinct from (p_order,p_amount) then raise exception 'provider effect conflict'; end if;
  return m.id;
 end if;
 if o.state<>'awaiting_payment' or o.expires_at<=clock_timestamp() or o.total_minor<>p_amount then raise exception 'charge requires reconciliation'; end if;
 select * into strict c from loxada_merch.stock_claim where order_id=p_order for update;
 if c.state<>'reserved' then raise exception 'claim not reserved'; end if;
 update loxada_merch.stock set reserved=reserved-c.quantity,allocated=allocated+c.quantity where sku_id=c.sku_id;
 update loxada_merch.stock_claim set state='allocated' where order_id=p_order;
 insert into loxada_merch.money_event(provider_account_key,provider_effect_id,order_id,signed_minor,currency) values('classroom-sandbox',p_effect,p_order,p_amount,'PHP') returning id into result;
 insert into loxada_merch.money_allocation select result,id,amount_minor from loxada_merch.obligation where order_id=p_order;
 if (select sum(amount_minor) from loxada_merch.money_allocation where event_id=result)<>p_amount then raise exception 'allocation mismatch'; end if;
 update loxada_merch.customer_order set state='paid' where id=p_order;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('money.verified','money_event',result,'money:'||result,
 jsonb_build_object('provider_account_key','classroom-sandbox','provider_effect_id',p_effect,'kind','charge','signed_minor',p_amount::text,'currency','PHP'));
 return result;
end $$;
create function loxada_merch.expire_checkout(p_order uuid) returns boolean
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare o loxada_merch.customer_order%rowtype; c loxada_merch.stock_claim%rowtype;
begin
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 if o.state<>'awaiting_payment' or o.expires_at>clock_timestamp() then return false; end if;
 select * into strict c from loxada_merch.stock_claim where order_id=p_order for update;
 if c.state<>'reserved' then raise exception 'claim inconsistent'; end if;
 update loxada_merch.stock set reserved=reserved-c.quantity where sku_id=c.sku_id;
 update loxada_merch.stock_claim set state='released' where order_id=p_order;
 update loxada_merch.customer_order set state='expired' where id=p_order;
 return true;
end $$;
create function loxada_merch.dispatch(p_actor uuid,p_order uuid,p_evidence text) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare o loxada_merch.customer_order%rowtype; c loxada_merch.stock_claim%rowtype; s loxada_merch.shipment%rowtype; result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into s from loxada_merch.shipment where order_id=p_order;
 if found then if s.dispatch_evidence<>p_evidence then raise exception 'dispatch conflict'; end if; return s.id; end if;
 if o.state<>'paid' then raise exception 'order not paid'; end if;
 select * into strict c from loxada_merch.stock_claim where order_id=p_order for update;
 if c.state<>'allocated' then raise exception 'claim not allocated'; end if;
 insert into loxada_merch.shipment(order_id,dispatch_evidence,dispatched_by) values(p_order,p_evidence,p_actor) returning id into result;
 update loxada_merch.stock set on_hand=on_hand-c.quantity,allocated=allocated-c.quantity where sku_id=c.sku_id;
 insert into loxada_merch.stock_movement(sku_id,shipment_id,delta) values(c.sku_id,result,-c.quantity);
 update loxada_merch.stock_claim set state='consumed' where order_id=p_order;
 update loxada_merch.customer_order set state='dispatched' where id=p_order;
 return result;
end $$;
create function loxada_merch.confirm_delivery(p_actor uuid,p_order uuid,p_evidence text) returns uuid
language plpgsql security invoker set search_path = pg_catalog,loxada_merch as $$
declare o loxada_merch.customer_order%rowtype; l loxada_merch.order_line%rowtype; s loxada_merch.shipment%rowtype;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into strict s from loxada_merch.shipment where order_id=p_order for update;
 if o.state='delivered' then if s.delivery_evidence<>p_evidence then raise exception 'delivery conflict'; end if; return s.id; end if;
 if o.state<>'dispatched' or length(trim(p_evidence))=0 or p_evidence is null then raise exception 'invalid delivery'; end if;
 select * into strict l from loxada_merch.order_line where order_id=p_order;
 update loxada_merch.shipment set delivery_evidence=p_evidence,delivered_by=p_actor,delivered_at=now() where id=s.id;
 update loxada_merch.customer_order set state='delivered' where id=p_order;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.line.fulfilled','fulfillment_line',s.id,'fulfill:'||s.id,
 jsonb_build_object('order_line_id',l.id::text,'shipment_line_id',s.id::text,'quantity',l.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency','PHP'));
 return s.id;
end $$;
do $$ declare t record; begin
 for t in select tablename from pg_tables where schemaname='loxada_merch' loop
 execute format('alter table loxada_merch.%I enable row level security',t.tablename);
 end loop;
end $$;
revoke all on all tables in schema loxada_merch from public,anon,authenticated,service_role;
revoke all on all functions in schema loxada_merch from public,anon,authenticated,service_role;
