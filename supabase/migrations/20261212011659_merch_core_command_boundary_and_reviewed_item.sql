-- P07/I10/FR-19: exact reviewed item metadata, with safe invalidation of historical unreviewed quotes.
do $guard$ begin if md5(pg_get_functiondef('merch_command(text,jsonb)'::regprocedure)) <> '14e5ac8d03f6cb64e1b101e826692b36' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('merch_checkout_command(text,jsonb)'::regprocedure)) <> '20e82cbec13ee948fe8285b97bf02b93' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('loxada_merch.accept_checkout(uuid,uuid,text)'::regprocedure)) <> '7891bdf06bc2ae70e8b22f0dfe41ca7b' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('merch_checkout_view()'::regprocedure)) <> 'e47e6e4f376909885b6dde0255e1667a' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('merch_prepare_fulfillment(text,jsonb)'::regprocedure)) <> '6939972972dfc2b052f7719efd3fd52e' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('loxada_merch.capture_order_item()'::regprocedure)) <> '126077a3e87034ff216bc538bbe460ac' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('merch_record_supplier_completion(jsonb)'::regprocedure)) <> 'ddb26013791c34abcf6379f1f0fda010' then raise exception 'concurrent definition change';end if;
if md5(pg_get_functiondef('loxada_merch.cart_quote_issue(uuid)'::regprocedure)) <> '00c38ace206336611343f8119e7c206d' then raise exception 'concurrent definition change';end if; end $guard$;
alter table loxada_merch.quote_line add column reviewed_item jsonb check(reviewed_item is null or jsonb_typeof(reviewed_item)='object');
create function loxada_merch.item_review_snapshot(p_sku uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('name',s.name,'product_name',p.name,'variant_label',s.variant_label,'size_label',s.size_label,'code',s.code,'specification',(select jsonb_build_object('id',v.id,'version',v.version,'specifications',v.specifications,'measurements',v.measurements) from loxada_merch.sku_specification v where v.sku_id=s.id order by v.version desc limit 1)) from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id where s.id=p_sku
$$;
create function loxada_merch.capture_quote_item() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 new.reviewed_item:=loxada_merch.item_review_snapshot(new.sku_id);
 if new.reviewed_item is null then raise exception 'unknown reviewed SKU';end if;
 return new;
end $$;
create trigger capture_quote_item before insert on loxada_merch.quote_line for each row execute function loxada_merch.capture_quote_item();
create function loxada_merch.capture_single_quote_line() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 if new.offer_id is not null then
 insert into loxada_merch.quote_line(quote_id,sku_id,offer_id,quantity,unit_minor) select new.id,o.sku_id,o.id,new.quantity,new.unit_minor from loxada_merch.offer o where o.id=new.offer_id;
 end if;return new;
end $$;
create trigger capture_single_quote_line after insert on loxada_merch.quote for each row execute function loxada_merch.capture_single_quote_line();
revoke all on function loxada_merch.item_review_snapshot(uuid),loxada_merch.capture_quote_item(),loxada_merch.capture_single_quote_line() from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_merch.accept_checkout(p_actor uuid, p_quote uuid, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare q quote; existing customer_order; r record; result uuid; line_id uuid; net bigint; total bigint; duration integer;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key)) not between 1 and 128 then raise exception 'invalid operation key';end if;
 select * into strict q from quote where id=p_quote and buyer_id=p_actor for update;
 select * into existing from customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then if existing.quote_id<>p_quote then raise exception 'checkout key conflict';end if;return existing.id;end if;
 if q.superseded_at is not null then raise exception 'cart quote superseded';end if;
 if q.cart_review and not loxada_merch.cart_quote_matches(p_actor,q.id) then raise exception 'cart terms changed';end if;
 if q.cart_review then perform 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled and amount_minor=q.shipping_minor for share;if not found then raise exception 'delivery terms changed';end if;end if;
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired';end if;
 select reservation_minutes into duration from checkout_config where singleton;
 if duration is null then raise exception 'reservation configuration required';end if;
 if not exists(select 1 from quote_line where quote_id=q.id) then raise exception 'product details changed; review a new quote';end if;
 select sum(quantity*unit_minor) into total from quote_line where quote_id=q.id;
 if total is null then raise exception 'empty quote';end if;
 -- Lock stable SKUs before offers (the same order as catalog/rights/count updates).
 perform 1 from sku where id in(select sku_id from quote_line where quote_id=q.id) order by id for update;
 -- Acquire all offer and stock locks in deterministic SKU order, revalidate each line.
 for r in select ql.*,o.effective_from,o.effective_to,o.unit_minor current_price,o.sku_id current_sku from quote_line ql join offer o on o.id=ql.offer_id where ql.quote_id=q.id order by ql.sku_id for share of o loop
  perform loxada_merch.require_distribution(r.sku_id);perform loxada_merch.require_product_media(r.sku_id);
  if r.reviewed_item is null or r.reviewed_item is distinct from loxada_merch.item_review_snapshot(r.sku_id) then raise exception 'product details changed; review a new quote';end if;
  if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'inventory under review';end if;
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 perform pg_advisory_xact_lock(80451331);
 if q.customer_terms_id is null or q.customer_terms_id is distinct from loxada_merch.current_customer_terms() then raise exception 'customer terms changed; review a new quote';end if;
 insert into customer_order(quote_id,buyer_id,operation_key,accepted_at,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id,customer_terms_id)
 values(q.id,p_actor,p_key,clock_timestamp(),clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id,q.customer_terms_id) returning id into result;
 insert into payment_operation(order_id,provider_account_key,effect_key,requested_minor,currency,state) values(result,'classroom-sandbox','classroom-order:'||result,total+q.shipping_minor,'PHP','requested');
 for r in select * from quote_line where quote_id=q.id order by sku_id loop
  net:=r.quantity*r.unit_minor;
  insert into order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,r.sku_id,r.offer_id,r.quantity,r.unit_minor) returning id into line_id;
  insert into stock_claim values(result,r.sku_id,r.quantity,'reserved');
  insert into obligation(order_id,kind,amount_minor,order_line_id) values(result,'item',net,line_id);
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',r.sku_id::text,'offer_version_id',r.offer_id::text,'quantity',r.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 end loop;
 if q.shipping_minor>0 then insert into obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor);end if;
 -- Remove only the accepted, unchanged cart quantities; other cart edits survive.
 delete from cart_line c using quote_line ql where ql.quote_id=q.id and c.buyer_id=p_actor and c.sku_id=ql.sku_id and c.offer_id=ql.offer_id and c.quantity=ql.quantity;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.cart_quote_issue(p_quote uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
select case when q.superseded_at is not null or q.expires_at<=clock_timestamp() then 'quote_expired' when q.cart_review and not loxada_merch.cart_quote_matches(q.buyer_id,q.id) then 'cart_changed' when q.customer_terms_id is distinct from loxada_merch.current_customer_terms() or q.customer_terms_id is null then 'terms_changed' when not exists(select 1 from loxada_merch.shipping_rate r where r.postal_code=q.delivery_snapshot->>'postal_code' and r.enabled and r.amount_minor=q.shipping_minor) then 'delivery_changed' when not exists(select 1 from loxada_merch.quote_line where quote_id=q.id) or exists(select 1 from loxada_merch.quote_line l where l.quote_id=q.id and (l.reviewed_item is null or l.reviewed_item is distinct from loxada_merch.item_review_snapshot(l.sku_id))) then 'metadata_changed' when exists(select 1 from loxada_merch.quote_line l join loxada_merch.offer o on o.id=l.offer_id left join loxada_merch.stock s on s.sku_id=l.sku_id where l.quote_id=q.id and (o.unit_minor<>l.unit_minor or o.sku_id<>l.sku_id or o.effective_from>clock_timestamp() or (o.effective_to is not null and o.effective_to<=clock_timestamp()) or not loxada_merch.has_right(l.sku_id,'distribution') or not loxada_merch.catalog_ready(l.sku_id) or loxada_merch.stock_count_hold(l.sku_id) or coalesce(s.on_hand-s.reserved-s.allocated,0)<l.quantity)) then 'items_changed' else null end from loxada_merch.quote q where q.id=p_quote
$function$;
CREATE OR REPLACE FUNCTION public.merch_checkout_view()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; cfg loxada_merch.checkout_config; result jsonb;
begin
 a:=loxada_merch.workspace_actor();select * into cfg from loxada_merch.checkout_config where singleton;
 if a.role='administrator' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'customer_terms',loxada_merch.customer_terms_view(loxada_merch.current_customer_terms()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'new_checkout_enabled',cfg.classroom_enabled and loxada_merch.current_customer_terms() is not null,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'current_offer',loxada_merch.cart_current_offer(c.sku_id),'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.catalog_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,q.delivery_snapshot,loxada_merch.cart_quote_issue(q.id) review_issue,loxada_merch.customer_terms_view(q.customer_terms_id) customer_terms,(select jsonb_agg(jsonb_build_object('name',coalesce(l.reviewed_item->>'name',s.name),'quantity',l.quantity,'unit_minor',l.unit_minor,'reviewed_item',l.reviewed_item) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and q.superseded_at is null and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;
CREATE FUNCTION loxada_merch.business_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; q loxada_merch.supplier_quote; c loxada_merch.supplier_commitment; d loxada_merch.supply_delivery; k uuid; result uuid; qty bigint; cost bigint; at_time timestamptz; ref text; req loxada_merch.supply_request; lead integer; pack integer; accepted text; product_row loxada_merch.product; due_days integer; observed bigint; disp text; pay loxada_merch.supplier_payable; inv loxada_merch.supplier_invoice; settled loxada_merch.supplier_settlement;target_offer loxada_merch.offer;advance_amount bigint;adv loxada_merch.supplier_advance;bal loxada_merch.supplier_balance;offset_amount bigint;cash_amount bigint;
revision_key uuid;revision_event_key uuid;fixed_fee bigint;receipt_cost bigint;credit_limit bigint;credit_terms text;recover_unused boolean;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if p_action='record_delivery_failure' then return loxada_merch.record_delivery_failure(a.id,p_data);
 elsif p_action='record_product_specification' then return loxada_merch.record_product_specification(a.id,p_data);
 elsif p_action in('propose_termination','accept_termination','decline_termination','withdraw_termination') then return loxada_merch.manage_termination(a,p_action,p_data);
 elsif p_action in('submit_advance_recovery','withdraw_advance_recovery','decline_advance_recovery','confirm_advance_recovery') then return loxada_merch.manage_advance_recovery(a,p_action,p_data);
 elsif p_action in('issue_supplier_credit','withdraw_supplier_credit','decline_supplier_credit','settle_supplier_credit') then return loxada_merch.manage_supplier_credit(a,p_action,p_data);
 elsif p_action in('counter_quote','withdraw_quote') then return loxada_merch.record_quote_negotiation(a,p_action,p_data);
 elsif p_action in('request_supplier_advance','confirm_supplier_advance') then return loxada_merch.manage_supplier_advance(a,p_action,p_data);
 elsif p_action='submit_quote' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict req from loxada_merch.supply_request where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  revision_key:=nullif(p_data->>'revision','')::uuid;revision_event_key:=nullif(p_data->>'revision_event','')::uuid;
  due_days:=(p_data->>'payment_due_days')::integer;
  k:=req.sku_id;lead:=(p_data->>'lead_days')::integer;pack:=(p_data->>'pack_size')::integer; qty:=(p_data->>'quantity')::bigint;cost:=nullif(p_data->>'cost','')::bigint;fixed_fee:=nullif(p_data->>'fixed_fee_minor','')::bigint;
  if coalesce(p_data->>'compensation_method','accepted_unit') not in('accepted_unit','fixed_fee_allocated') or ((p_data->>'compensation_method'='fixed_fee_allocated') is true) is distinct from (fixed_fee is not null) or (cost is null) is distinct from (fixed_fee is not null) then raise exception 'choose exact compensation terms';end if;
  if qty is null or pack is null or pack<1 or qty%pack<>0 or qty>req.quantity then raise exception 'invalid quoted units';end if;
  advance_amount:=coalesce(nullif(p_data->>'advance_minor','')::bigint,0);
  if advance_amount<0 or advance_amount::numeric>coalesce(fixed_fee::numeric,qty::numeric*cost) then raise exception 'advance exceeds quotation';end if;
  credit_limit:=coalesce(nullif(p_data->>'credit_limit_minor','')::bigint,0);credit_terms:=nullif(btrim(p_data->>'credit_terms'),'');
  if credit_limit<0 or credit_limit::numeric>coalesce(fixed_fee::numeric,qty::numeric*cost) or (credit_limit>0) is distinct from (credit_terms is not null) or coalesce(length(credit_terms),0)>2000 then raise exception 'invalid contractual credit scope';end if;
  recover_unused:=coalesce((p_data->>'recover_unused_advance')::boolean,false);if recover_unused and advance_amount<=0 then raise exception 'recovery term requires agreed advance';end if;
  at_time:=(p_data->>'valid_until')::timestamptz;
  select * into q from loxada_merch.supplier_quote where id=(p_data->>'key')::uuid;
  if found then
   if (q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.revision_of,q.revision_event_id,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms,q.recover_unused_advance) is distinct from (a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms,recover_unused) then raise exception 'quote key conflict';end if;return q.id;
  end if;
  if at_time is null or at_time<=clock_timestamp() or at_time>clock_timestamp()+interval '366 days' then raise exception 'invalid validity';end if;
  insert into loxada_merch.supplier_quote(id,supplier_id,sku_id,quantity,unit_cost_minor,terms,valid_until,request_id,lead_days,pack_size,rights_terms,payment_due_days,advance_minor,revision_of,revision_event_id,fixed_fee_minor,credit_limit_minor,credit_terms,recover_unused_advance) values((p_data->>'key')::uuid,a.id,k,qty,cost,p_data->>'terms',at_time,req.id,lead,pack,p_data->>'rights_terms',due_days,advance_amount,revision_key,revision_event_key,fixed_fee,credit_limit,credit_terms,recover_unused) returning id into result;
  return result;
 elsif p_action='supplier_accept_order' or p_action='supplier_decline_order' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  perform loxada_merch.require_supplier_relationship(a.id);
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  accepted:=case when p_action='supplier_accept_order' then 'accepted' else 'declined' end;
  if q.supplier_decision is not null then if q.supplier_decision<>accepted then raise exception 'decision conflict';end if;return q.id;end if;
  if q.valid_until<=clock_timestamp() or not exists(select 1 from loxada_merch.procurement_intent i join loxada_merch.authority_evidence e on e.id=i.hold_id where i.id=q.intent_id and i.state='granted' and e.expires_at>clock_timestamp()) then raise exception 'current authorized order required';end if;
  update loxada_merch.supplier_quote set supplier_decision=accepted,supplier_decided_at=clock_timestamp() where id=q.id;return q.id;
 elsif p_action='submit_invoice' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  k:=(p_data->>'key')::uuid;ref:=trim(p_data->>'invoice_ref');cost:=(p_data->>'cost')::bigint;
  perform 1 from loxada_merch.account where id=a.id for update;
  if exists(select 1 from loxada_merch.supplier_advance where supplier_id=a.id and invoice_ref=ref) then raise exception 'invoice already used';end if;
  if cost is distinct from pay.amount_minor then raise exception 'invoice amount mismatch';end if;
  select * into inv from loxada_merch.supplier_invoice where payable_id=pay.id;
  if found then if (inv.id,inv.supplier_id,inv.invoice_ref,inv.amount_minor) is distinct from (k,a.id,ref,cost) then raise exception 'invoice conflict';end if;return inv.id;end if;
  insert into loxada_merch.supplier_invoice(id,payable_id,supplier_id,invoice_ref,amount_minor) values(k,pay.id,a.id,ref,cost);return k;
 elsif p_action='submit_delivery' then
  if a.role not in ('wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid and supplier_id=a.id for update;
  qty:=(p_data->>'quantity')::bigint;k:=(p_data->>'key')::uuid;
  select * into d from loxada_merch.supply_delivery where operation_key=k;
  if found then if (d.commitment_id,d.quantity,d.evidence) is distinct from (c.id,qty,p_data->>'evidence') then raise exception 'delivery key conflict';end if;return d.id;end if;
  if loxada_merch.contract_advance(c.id)>0 and not exists(select 1 from loxada_merch.supplier_advance where commitment_id=c.id and confirmed_at is not null) then raise exception 'agreed advance remains outstanding';end if;
  if qty<=0 or qty>loxada_merch.supply_uncommitted_quantity(c.id) then raise exception 'quantity exceeds commitment';end if;
  insert into loxada_merch.supply_delivery(commitment_id,operation_key,quantity,evidence) values(c.id,k,qty,p_data->>'evidence') returning id into result;return result;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 case p_action
 when 'review_supplier' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if not exists(select 1 from loxada_merch.account where id=k and active and role in ('wholesale_supplier','commission_supplier')) or coalesce(length(ref),0) not between 1 and 500 then raise exception 'supplier review evidence required';end if;
  insert into loxada_merch.supplier_relationship(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id) on conflict(supplier_id) do update set active=excluded.active,evidence=excluded.evidence,reviewed_by=excluded.reviewed_by,reviewed_at=clock_timestamp();
  insert into loxada_merch.supplier_relationship_event(supplier_id,active,evidence,reviewed_by) values(k,(p_data->>'enabled')::boolean,ref,a.id);
  result:=k;
 when 'create_replacement_request' then
  result:=loxada_merch.create_replacement_request(a.id,p_data);
 when 'create_supply_request' then
  k:=(p_data->>'id')::uuid;perform loxada_merch.require_supplier_relationship(k);
  if (p_data->>'required_by')::date<(clock_timestamp() at time zone 'Asia/Manila')::date then raise exception 'delivery date already past';end if;
  insert into loxada_merch.supply_request(id,supplier_id,sku_id,quantity,specifications,required_by,created_by) values((p_data->>'key')::uuid,k,(p_data->>'sku')::uuid,(p_data->>'quantity')::bigint,p_data->>'terms',(p_data->>'required_by')::date,a.id) on conflict(id) do nothing returning id into result;
  if result is null then select id into result from loxada_merch.supply_request where id=(p_data->>'key')::uuid and supplier_id=k and sku_id=(p_data->>'sku')::uuid and quantity=(p_data->>'quantity')::bigint and specifications=p_data->>'terms' and required_by=(p_data->>'required_by')::date and created_by=a.id; if result is null then raise exception 'request key conflict';end if;end if;
 when 'create_product' then
  insert into loxada_merch.product(name,category,franchise,description,created_by) values(trim(p_data->>'name'),trim(p_data->>'category'),nullif(trim(p_data->>'franchise'),''),nullif(trim(p_data->>'description'),''),a.id) returning id into result;
 when 'create_sku' then
  if coalesce(length(trim(p_data->>'code')),0) not between 1 and 80 or coalesce(length(trim(p_data->>'rights')),0) not between 1 and 500 then raise exception 'required SKU details';end if;
  select * into strict product_row from loxada_merch.product where id=(p_data->>'id')::uuid for share;
  insert into loxada_merch.sku(product_id,code,name,category,description,rights_reference,variant_label,size_label) values(product_row.id,trim(p_data->>'code'),product_row.name||' — '||trim(p_data->>'variant_label')||case when nullif(trim(p_data->>'size_label'),'') is not null then ' · '||trim(p_data->>'size_label') else '' end,product_row.category,product_row.description,trim(p_data->>'rights'),trim(p_data->>'variant_label'),nullif(trim(p_data->>'size_label'),'')) returning id into result;
 when 'request_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid;
  if q.intent_id is not null then return q.intent_id;end if;
  perform loxada_merch.require_supplier_relationship(q.supplier_id);
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if q.intent_id is not null then return q.intent_id;end if;
  if not exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.reviewable) then raise exception 'quotation no longer current';end if;
  if exists(select 1 from loxada_merch.supplier_quote other join loxada_merch.procurement_intent pi on pi.id=other.intent_id where other.request_id=q.request_id and other.id<>q.id and pi.state<>'never_bound') then raise exception 'another quotation already under authority';end if;
  if q.valid_until<=clock_timestamp() or q.declined_at is not null then raise exception 'quote not valid';end if;
  insert into loxada_merch.procurement_intent(supplier_id,sku_id,quantity,unit_cost_minor,evidence_hash,created_by,advance_minor,fixed_fee_minor,credit_limit_minor,credit_terms_hash,recover_unused_advance) values(q.supplier_id,q.sku_id,q.quantity,q.unit_cost_minor,encode(sha256(convert_to((jsonb_build_object('quote',q.id,'supplier',q.supplier_id,'sku',q.sku_id,'quantity',q.quantity,'cost',q.unit_cost_minor,'terms',q.terms,'valid_until',q.valid_until,'request',q.request_id,'lead_days',q.lead_days,'pack_size',q.pack_size,'rights_terms',q.rights_terms,'payment_due_days',q.payment_due_days,'advance_minor',q.advance_minor,'revision_of',q.revision_of,'revision_event_id',q.revision_event_id)||coalesce((select jsonb_build_object('predecessor_termination_id',r.predecessor_termination_id) from loxada_merch.supply_request r where r.id=q.request_id and r.predecessor_termination_id is not null),'{}'::jsonb)||case when q.fixed_fee_minor is not null then jsonb_build_object('fixed_fee_minor',q.fixed_fee_minor,'trigger','allocated_on_acceptance') else '{}'::jsonb end||case when q.credit_limit_minor>0 then jsonb_build_object('credit_limit_minor',q.credit_limit_minor,'credit_terms',q.credit_terms) else '{}'::jsonb end||case when q.recover_unused_advance then jsonb_build_object('recover_unused_advance',true) else '{}'::jsonb end)::text,'UTF8')),'hex'),a.id,q.advance_minor,q.fixed_fee_minor,q.credit_limit_minor,q.credit_terms_hash,q.recover_unused_advance) returning id into result;
  update loxada_merch.supplier_quote set intent_id=result where id=q.id;
  perform loxada_link.request_intent(result,a.id);
 when 'decline_quote' then
  select * into strict q from loxada_merch.supplier_quote where id=(p_data->>'id')::uuid;
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if q.declined_at is not null then return q.id;end if;
  if not exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.reviewable) then raise exception 'quotation no longer current';end if;
  update loxada_merch.supplier_quote set declined_at=clock_timestamp() where id=q.id returning id into result;
 when 'bind_intent','release_intent' then
  select * into strict q from loxada_merch.supplier_quote where intent_id=(p_data->>'id')::uuid;
  if p_action='bind_intent' then perform loxada_merch.require_supplier_relationship(q.supplier_id);end if;
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=q.id for update;
  if p_action='bind_intent' then if exists(select 1 from loxada_merch.quote_version_status v where v.quote_id=q.id and v.superseded) then raise exception 'quotation no longer current';end if;if q.valid_until<=clock_timestamp() or q.supplier_decision is distinct from 'accepted' then raise exception 'current mutual acceptance required';end if;end if;
  result:=loxada_link.resolve_intent(q.intent_id,a.id,p_action='bind_intent');
 when 'configure_supplier_sandbox' then
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
  update loxada_merch.checkout_config set supplier_sandbox_enabled=(p_data->>'enabled')::boolean where singleton;result:=a.id;
 when 'settle_supplier' then
  select * into strict pay from loxada_merch.supplier_payable where id=(p_data->>'id')::uuid for update;
  select * into settled from loxada_merch.supplier_settlement where payable_id=pay.id;
  if found then return settled.id;end if;
  select * into bal from loxada_merch.supplier_balance where payable_id=pay.id;
  if found then return bal.id;end if;
  if exists(select 1 from loxada_merch.supplier_credit_note where payable_id=pay.id and cancelled_at is null) then raise exception 'supplier credit requires review before settlement';end if;
  if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') or not exists(select 1 from loxada_merch.checkout_config where singleton and supplier_sandbox_enabled) then raise exception 'supplier sandbox unavailable';end if;
  select * into strict inv from loxada_merch.supplier_invoice where payable_id=pay.id and supplier_id=pay.supplier_id and amount_minor=pay.amount_minor;
  if loxada_merch.contract_advance(pay.commitment_id)>0 then
   select * into strict adv from loxada_merch.supplier_advance where commitment_id=pay.commitment_id and confirmed_at is not null for update;
   offset_amount:=least(pay.amount_minor,loxada_merch.advance_remaining(pay.commitment_id));
   cash_amount:=pay.amount_minor-offset_amount;
   if offset_amount>0 then
    insert into loxada_merch.supplier_balance(payable_id,invoice_id,advance_id,gross_minor,advance_minor,cash_minor,approved_by,provider_effect_key) values(pay.id,inv.id,adv.id,pay.amount_minor,offset_amount,cash_amount,a.id,case when cash_amount>0 then 'supplier-balance:'||pay.id end) returning id into result;
    insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('supplier.balance.closed','supplier_balance',result,'supplier-balance:'||result,jsonb_build_object('advance_key',adv.id::text,'advance_minor',offset_amount::text,'cash_minor',cash_amount::text,'currency','PHP','gross_minor',pay.amount_minor::text,'payable_key',pay.id::text,'provider_effect_key',case when cash_amount>0 then 'supplier-balance:'||pay.id else 'none' end,'supplier_key',pay.supplier_id::text));
    return result;
   end if;
  end if;
  -- Deterministic classroom-only simulated provider. No external transfer.
  insert into loxada_merch.supplier_settlement(payable_id,invoice_id,approved_by,amount_minor,currency,provider_account_key,provider_effect_key) values(pay.id,inv.id,a.id,pay.amount_minor,'PHP','classroom-supplier-sandbox','supplier-payable:'||pay.id) returning id into result;
 when 'observe_delivery' then
  select * into strict d from loxada_merch.supply_delivery where id=(p_data->>'id')::uuid for update;
  observed:=(p_data->>'quantity')::bigint;ref:=trim(p_data->>'evidence');
  if observed is null or observed<0 or observed>d.quantity or coalesce(length(ref),0) not between 1 and 500 then raise exception 'invalid actual receipt';end if;
  if d.observed_at is not null then if (d.observed_quantity,d.observation_evidence) is distinct from (observed,ref) then raise exception 'receipt observation conflict';end if;return d.id;end if;
  update loxada_merch.supply_delivery set observed_quantity=observed,observation_evidence=ref,observed_at=clock_timestamp(),observed_by=a.id where id=d.id;result:=d.id;
 when 'receive_delivery' then
  result:=loxada_merch.inspect_supplier_delivery(a.id,p_data);
 when 'withdraw_offer' then
  k:=(p_data->>'id')::uuid;ref:=trim(p_data->>'evidence');
  if coalesce(length(ref),0) not between 1 and 500 then raise exception 'withdrawal reason required';end if;
  select * into strict target_offer from loxada_merch.offer where id=k;
  perform 1 from loxada_merch.sku where id=target_offer.sku_id for update;
  select * into strict target_offer from loxada_merch.offer where id=k for update;
  if target_offer.withdrawn_by is not null then
   if (target_offer.withdrawn_by,target_offer.withdrawal_evidence) is distinct from (a.id,ref) then raise exception 'withdrawal replay conflict';end if;
   return k;
  end if;
  at_time:=clock_timestamp();
  if target_offer.effective_from>=at_time or (target_offer.effective_to is not null and target_offer.effective_to<=at_time) then raise exception 'offer no longer current';end if;
  update loxada_merch.offer set effective_to=at_time,withdrawn_by=a.id,withdrawal_evidence=ref where id=k returning id into result;
 when 'publish_offer' then
  k:=(p_data->>'id')::uuid;cost:=(p_data->>'cost')::bigint;
  if cost not between 1 and 1000000000 then raise exception 'invalid price';end if;
  perform 1 from loxada_merch.sku where id=k and length(trim(rights_reference))>0 for update;
  if not found then raise exception 'rights evidence missing';end if;
  perform 1 from loxada_merch.stock where sku_id=k and on_hand>0;
  if not found then raise exception 'received stock required';end if;
  at_time:=clock_timestamp();
  update loxada_merch.offer set effective_to=at_time where sku_id=k and effective_from<at_time and (effective_to is null or effective_to>at_time);
  insert into loxada_merch.offer(sku_id,unit_minor,currency,effective_from) values(k,cost,'PHP',at_time) returning id into result;
 when 'dispatch','deliver' then
  ref:=trim(p_data->>'evidence');if coalesce(length(ref),0) not between 1 and 500 then raise exception 'evidence required';end if;
  if p_action='dispatch' then result:=loxada_merch.dispatch(a.id,(p_data->>'id')::uuid,ref);else result:=loxada_merch.confirm_delivery(a.id,(p_data->>'id')::uuid,ref);end if;
 else raise exception 'invalid action';
 end case;
 return result;
end $function$;
revoke all on function loxada_merch.business_command(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_command(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.business_command(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.checkout_command(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; o loxada_merch.offer; q loxada_merch.quote; co loxada_merch.customer_order; c loxada_merch.stock_claim; rate loxada_merch.shipping_rate; k uuid; n bigint; result uuid; checkout_enabled boolean; quote_duration integer; zip text; rec text; addr text; delivery jsonb;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid input';end if;
 if a.role='administrator' then
  if p_action='configure_checkout' then
   if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'classroom only';end if;
   update loxada_merch.checkout_config set classroom_enabled=(p_data->>'enabled')::boolean, reservation_minutes=coalesce((p_data->>'reservation_minutes')::integer,reservation_minutes),quote_minutes=coalesce((p_data->>'quote_minutes')::integer,quote_minutes) where singleton; if (p_data->>'enabled')::boolean and exists(select 1 from loxada_merch.checkout_config where reservation_minutes is null or quote_minutes is null) then raise exception 'configure quote and reservation duration';end if;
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
 if p_action='cancel_unpaid' then return loxada_merch.cancel_unpaid(a.id,(p_data->>'id')::uuid);end if;
 select classroom_enabled,quote_minutes into checkout_enabled,quote_duration from loxada_merch.checkout_config where singleton for share;
 if not checkout_enabled or not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'payment unavailable';end if;
 if p_action='prepare_quote' then
  k:=(p_data->>'key')::uuid;n:=(p_data->>'quantity')::bigint;
  zip:=trim(p_data->>'postal_code');rec:=trim(p_data->>'recipient');addr:=trim(p_data->>'address');
  if k is null or n is null or n not between 1 and 1000 or coalesce(length(rec),0) not between 1 and 150 or coalesce(length(addr),0) not between 1 and 500 then raise exception 'invalid delivery information';end if;
  delivery:=jsonb_build_object('recipient',rec,'address',addr,'postal_code',zip);
  select * into q from loxada_merch.quote where id=k;
  if found then
   if (q.buyer_id,q.offer_id,q.quantity,q.delivery_snapshot) is distinct from (a.id,(p_data->>'id')::uuid,n,delivery) then raise exception 'quote conflict';end if;return q.id;
  end if;
  select * into strict o from loxada_merch.offer where id=(p_data->>'id')::uuid and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp());
  perform loxada_merch.require_distribution(o.sku_id);perform loxada_merch.require_product_media(o.sku_id);
  perform 1 from loxada_merch.offer where id=o.id and effective_from<=clock_timestamp() and (effective_to is null or effective_to>clock_timestamp()) for share;if not found then raise exception 'offer changed';end if;
  select * into strict rate from loxada_merch.shipping_rate where postal_code=zip and enabled for share;
  if not exists(select 1 from loxada_merch.stock where sku_id=o.sku_id and on_hand-reserved-allocated>=n) then raise exception 'insufficient stock';end if;
  insert into loxada_merch.quote(id,buyer_id,offer_id,quantity,unit_minor,shipping_minor,delivery_snapshot,expires_at) values(k,a.id,o.id,n,o.unit_minor,rate.amount_minor,delivery,clock_timestamp()+make_interval(mins=>quote_duration)) returning id into result;
  return result;
 elsif p_action='place_order' then
  k:=(p_data->>'id')::uuid;
  select * into strict q from loxada_merch.quote where id=k and buyer_id=a.id;
  select id into result from loxada_merch.customer_order where quote_id=k and buyer_id=a.id;
  if result is not null then return result;end if;
  if not exists(select 1 from loxada_merch.shipping_rate where postal_code=q.delivery_snapshot->>'postal_code' and enabled and amount_minor=q.shipping_minor) then raise exception 'delivery terms changed';end if;
  if q.customer_terms_id is null or q.customer_terms_id::text is distinct from p_data->>'terms_id' then raise exception 'confirm exact customer terms';end if;
  return loxada_merch.accept_checkout(a.id,k,'quote:'||k);
 elsif p_action='classroom_payment' then
  select * into strict co from loxada_merch.customer_order where id=(p_data->>'id')::uuid and buyer_id=a.id for update;
  return loxada_merch.confirm_sandbox_charge(co.id,'classroom-order:'||co.id,co.total_minor);
 else raise exception 'invalid action';end if;
end $function$;
revoke all on function loxada_merch.checkout_command(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_checkout_command(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.checkout_command(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.prepare_fulfillment(p_actor uuid, p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;l loxada_merch.order_line;f loxada_merch.fulfillment_preparation;q bigint;ev text;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if;if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action not in('record_pick','record_pack') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid preparation action';end if;
 select * into strict o from loxada_merch.customer_order where id=(p_data->>'id')::uuid for update;
 select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=o.id;
 q:=(p_data->>'quantity')::bigint;ev:=trim(p_data->>'evidence');
 if q is distinct from l.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'verify exact allocated line quantity and evidence';end if;
 select * into f from loxada_merch.fulfillment_preparation where order_line_id=l.id for update;
 if found and p_action='record_pick' then if (f.quantity,f.pick_evidence,f.picked_by) is distinct from (q,ev,a.id) then raise exception 'pick replay conflict';end if;return l.id;end if;
 if f.packed_at is not null and p_action='record_pack' then if (f.quantity,f.pack_evidence,f.packed_by) is distinct from (q,ev,a.id) then raise exception 'pack replay conflict';end if;return l.id;end if;
 if o.state<>'paid' or loxada_merch.dispatch_block_reason(o.id) is not null or not exists(select 1 from loxada_merch.stock_claim c where c.order_id=o.id and c.sku_id=l.sku_id and c.quantity=l.quantity and c.state='allocated') then raise exception 'order not eligible for preparation';end if;
 if p_action='record_pick' then
 insert into loxada_merch.fulfillment_preparation(order_line_id,quantity,picked_by,pick_evidence) values(l.id,q,a.id,ev);
 else
 if f.order_line_id is null then raise exception 'pick verification required';end if;
 update loxada_merch.fulfillment_preparation set packed_by=a.id,packed_at=clock_timestamp(),pack_evidence=ev where order_line_id=l.id;
 end if;
 return l.id;
end$function$;
revoke all on function loxada_merch.prepare_fulfillment(uuid,text,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_prepare_fulfillment(p_action text, p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.prepare_fulfillment(a.id,p_action,p_data);end $$;
CREATE FUNCTION loxada_merch.record_supplier_completion(p_actor uuid, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; c loxada_merch.supplier_commitment; old loxada_merch.supplier_completion_record; state jsonb; v text; k uuid; ev text;
begin
 select * into a from loxada_merch.account where id=p_actor and active for update; if a.id is null then raise exception 'not authorized' using errcode='42501';end if; if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid completion input';end if;
 k:=(p_data->>'key')::uuid;ev:=btrim(p_data->>'evidence');
 if k is null or coalesce(length(ev),0) not between 1 and 500 or coalesce(p_data->>'revision','') !~ '^[0-9a-f]{64}$' then raise exception 'current reviewed completion evidence required';end if;
 perform 1 from loxada_merch.supply_delivery where commitment_id=(p_data->>'id')::uuid order by id for update;
 select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid for update;
 select * into old from loxada_merch.supplier_completion_record where id=k;
 if found then
  if (old.commitment_id,old.evidence_hash,old.review_evidence,old.recorded_by) is distinct from (c.id,p_data->>'revision',ev,a.id) then raise exception 'completion replay conflict';end if;
  return k;
 end if;
 -- Serialize with payable settlement and concern commands and physical custody releases.
 perform 1 from loxada_merch.supplier_payable where commitment_id=c.id order by id for update;
 state:=loxada_merch.supplier_completion(c.id);v:=loxada_merch.supplier_completion_revision(c.id);
 if state->>'state' is distinct from 'supply_finance_reconciled' or v is distinct from p_data->>'revision' then raise exception 'supplier completion evidence changed';end if;
 select * into old from loxada_merch.supplier_completion_record where commitment_id=c.id and evidence_hash=v;
 if found then return old.id;end if;
 insert into loxada_merch.supplier_completion_record(id,commitment_id,evidence_hash,reconciliation,review_evidence,recorded_by) values(k,c.id,v,state,ev,a.id);
 return k;
end $function$;
revoke all on function loxada_merch.record_supplier_completion(uuid,jsonb) from public,anon,authenticated,service_role;
create or replace function public.merch_record_supplier_completion(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$ declare a loxada_merch.account;begin a:=loxada_merch.workspace_actor();return loxada_merch.record_supplier_completion(a.id,p_data);end $$;
