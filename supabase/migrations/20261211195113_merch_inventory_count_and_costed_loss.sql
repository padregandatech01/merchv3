-- B13/P08/FR-PH03/CMD26/I17: current-cutoff count, explicit negative movement, preserved claims.
alter table loxada_merch.stock add column revision bigint not null default 0 check(revision>=0);
create function loxada_merch.bump_stock_revision() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 if (new.on_hand,new.reserved,new.allocated) is distinct from (old.on_hand,old.reserved,old.allocated) then new.revision:=old.revision+1;else new.revision:=old.revision;end if;return new;
end$$;
create trigger stock_revision before update on loxada_merch.stock for each row execute function loxada_merch.bump_stock_revision();
revoke all on function loxada_merch.bump_stock_revision() from public,anon,authenticated,service_role;
create table loxada_merch.inventory_count(
 id uuid primary key,sku_id uuid not null references loxada_merch.stock(sku_id),stock_revision bigint not null,
 expected_on_hand bigint not null check(expected_on_hand>=0),expected_reserved bigint not null check(expected_reserved>=0),expected_allocated bigint not null check(expected_allocated>=0),
 observed_on_hand bigint not null check(observed_on_hand>=0),count_evidence text not null check(length(trim(count_evidence)) between 1 and 500),
 counted_by uuid not null references loxada_merch.account(id),counted_at timestamptz not null default clock_timestamp(),
 state text not null check(state in ('matched','discrepancy','superseded','loss_reconciled')),
 resolved_at timestamptz,resolved_by uuid references loxada_merch.account(id),resolution_evidence text,
 check((state in('superseded','loss_reconciled'))=(resolved_at is not null and resolved_by is not null and resolution_evidence is not null)));
alter table loxada_merch.inventory_count enable row level security;
revoke all on loxada_merch.inventory_count from public,anon,authenticated,service_role;
create unique index one_open_stock_count on loxada_merch.inventory_count(sku_id) where state='discrepancy';
alter table loxada_merch.stock_movement add column count_id uuid unique references loxada_merch.inventory_count(id);
alter table loxada_merch.stock_movement drop constraint stock_movement_check,add check(num_nonnulls(receipt_id,shipment_id,return_id,count_id)=1 and ((receipt_id is not null or return_id is not null) and delta>0 or (shipment_id is not null or count_id is not null) and delta<0));
create function loxada_merch.stock_count_hold(p_sku uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.inventory_count where sku_id=p_sku and state='discrepancy')
$$;
revoke all on function loxada_merch.stock_count_hold(uuid) from public,anon,authenticated,service_role;
create function public.merch_inventory_count(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;s loxada_merch.stock;c loxada_merch.inventory_count;k uuid;sku_key uuid;qty bigint;v bigint;ev text;delta bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 or p_action not in('record_count','reconcile_count_loss') then raise exception 'invalid count action';end if;
 ev:=trim(p_data->>'evidence');if coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual count evidence required';end if;
 if p_action='record_count' then
 k:=(p_data->>'key')::uuid;sku_key:=(p_data->>'id')::uuid;qty:=(p_data->>'quantity')::bigint;v:=(p_data->>'revision')::bigint;
 if k is null or qty is null or qty<0 or v is null then raise exception 'exact count and revision required';end if;
 perform 1 from loxada_merch.sku where id=sku_key for update;
 select * into strict s from loxada_merch.stock where sku_id=sku_key for update;
 select * into c from loxada_merch.inventory_count where id=k;
 if found then if (c.sku_id,c.stock_revision,c.observed_on_hand,c.count_evidence,c.counted_by) is distinct from (sku_key,v,qty,ev,a.id) then raise exception 'count replay conflict';end if;return k;end if;
 if s.revision<>v then raise exception 'stock changed; recount at current cutoff';end if;
 update loxada_merch.inventory_count set state='superseded',resolved_at=clock_timestamp(),resolved_by=a.id,resolution_evidence='Superseded by count '||k where sku_id=sku_key and state='discrepancy';
 insert into loxada_merch.inventory_count(id,sku_id,stock_revision,expected_on_hand,expected_reserved,expected_allocated,observed_on_hand,count_evidence,counted_by,state) values(k,sku_key,v,s.on_hand,s.reserved,s.allocated,qty,ev,a.id,case when qty=s.on_hand then 'matched' else 'discrepancy' end);
 return k;
 else
 k:=(p_data->>'id')::uuid;select sku_id into strict sku_key from loxada_merch.inventory_count where id=k;
 perform 1 from loxada_merch.sku where id=sku_key for update;
 select * into strict s from loxada_merch.stock where sku_id=sku_key for update;
 select * into strict c from loxada_merch.inventory_count where id=k for update;
 if c.state='loss_reconciled' then if (c.resolved_by,c.resolution_evidence) is distinct from (a.id,ev) then raise exception 'reconciliation replay conflict';end if;return k;end if;
 if c.state<>'discrepancy' or c.stock_revision<>s.revision or c.expected_on_hand<>s.on_hand then raise exception 'count no longer current; recount';end if;
 delta:=c.observed_on_hand-s.on_hand;
 if delta>=0 then raise exception 'surplus requires verified acquisition or return provenance';end if;
 if c.observed_on_hand<s.reserved+s.allocated then raise exception 'count shortage affects outstanding claims; reconcile orders before adjustment';end if;
 update loxada_merch.stock set on_hand=on_hand+delta where sku_id=sku_key;
 insert into loxada_merch.stock_movement(sku_id,count_id,delta) values(sku_key,k,delta);
 update loxada_merch.inventory_count set state='loss_reconciled',resolved_by=a.id,resolved_at=clock_timestamp(),resolution_evidence=ev where id=k;
 return k;
 end if;
end$$;
revoke all on function public.merch_inventory_count(text,jsonb) from public,anon,service_role;
grant execute on function public.merch_inventory_count(text,jsonb) to authenticated;
CREATE OR REPLACE FUNCTION loxada_merch.record_inventory_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare pool loxada_merch.inventory_cost_pool; current_qty bigint;delta_value bigint;line_id uuid;original_qty bigint;original_cost bigint;previous_qty bigint;fulfillment_id uuid;
begin
 select on_hand into strict current_qty from loxada_merch.stock where sku_id=new.sku_id for update;
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(new.sku_id,0,0) on conflict do nothing;
 select * into strict pool from loxada_merch.inventory_cost_pool where sku_id=new.sku_id for update;
 if pool.quantity<>current_qty-new.delta then raise exception 'inventory cost quantity mismatch; reconcile opening balance';end if;
 if new.receipt_id is not null then
 select (r.quantity::numeric*c.unit_cost_minor)::bigint into strict delta_value from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where r.id=new.receipt_id and c.sku_id=new.sku_id and r.quantity=new.delta;
 elsif new.shipment_id is not null or new.count_id is not null then
 if pool.quantity< -new.delta then raise exception 'insufficient costed stock';end if;
 delta_value:=-floor(pool.value_minor::numeric*(-new.delta)/pool.quantity)::bigint;
 elsif new.return_id is not null then
 select rt.order_line_id,loxada_merch.recognized_quantity(l.id),coalesce(dl.received_cost_minor,-ce.value_delta_minor),sl.id into strict line_id,original_qty,original_cost,fulfillment_id from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id join loxada_merch.shipment_line sl on sl.order_line_id=l.id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id left join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=sl.id where rt.id=new.return_id and l.sku_id=new.sku_id;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.customer_return rt on rt.id=sm.return_id where rt.order_line_id=line_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'return cost exceeds original dispatch';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 else raise exception 'unrecognized stock movement';end if;
 update loxada_merch.inventory_cost_pool set quantity=current_qty,value_minor=pool.value_minor+delta_value where sku_id=new.sku_id;
 insert into loxada_merch.inventory_cost_entry(movement_id,sku_id,quantity_delta,value_delta_minor) values(new.id,new.sku_id,new.delta,delta_value);
 if new.return_id is not null then
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',new.id,'sale-cost:'||new.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',delta_value::text,'fulfillment_line_id',fulfillment_id::text,'stock_movement_id',new.id::text,'quantity',new.delta::text,'unit','each'));
 end if;
 return new;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.capture_stock_movement()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',new.id,'stock:'||new.id,jsonb_build_object('currency','PHP','movement_kind',case when new.receipt_id is not null then 'receipt' when new.return_id is not null then 'return' when new.count_id is not null then 'count_loss' else 'dispatch' end,'quantity',new.delta::text,'sku_id',new.sku_id::text,'source_record_key',coalesce(new.receipt_id,new.shipment_id,new.return_id,new.count_id)::text,'unit','each'));
 return new;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.source_evidence_audit()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 with expected(event_type,entity_type,entity_id,effect_key,payload) as (
 select 'order.line.accepted','order_line',l.id,'accept:'||l.id,jsonb_build_object('order_id',o.id::text,'customer_key',o.buyer_id::text,'sku_id',l.sku_id::text,'offer_version_id',l.offer_id::text,'quantity',l.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency',o.currency) from loxada_merch.order_line l join loxada_merch.customer_order o on o.id=l.order_id
 union all select 'sale.line.fulfilled','fulfillment_line',sl.id,'fulfill:'||sl.id,jsonb_build_object('order_line_id',l.id::text,'shipment_line_id',sl.id::text,'quantity',sl.quantity::text,'unit','each','net_minor',l.net_minor::text,'currency','PHP') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id
 union all select 'money.verified','money_event',m.id,'money:'||m.id,jsonb_build_object('provider_account_key',m.provider_account_key,'provider_effect_id',m.provider_effect_id,'kind','charge','signed_minor',m.signed_minor::text,'currency',m.currency) from loxada_merch.money_event m
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null then 'return' when m.count_id is not null then 'count_loss' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id,m.count_id)::text,'unit','each') from loxada_merch.stock_movement m
 union all select 'supplier.payable.recognized','supplier_payable',p.id,'payable:'||p.id,jsonb_build_object('amount_minor',p.amount_minor::text,'commitment_key',p.commitment_id::text,'currency',p.currency,'due_on',p.due_on::text,'receipt_key',p.receipt_id::text,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_payable p
 union all select 'supplier.settlement.confirmed','supplier_settlement',s.id,'settlement:'||s.id,jsonb_build_object('amount_minor',s.amount_minor::text,'currency',s.currency,'payable_key',p.id::text,'provider_effect_key',s.provider_effect_key,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_settlement s join loxada_merch.supplier_payable p on p.id=s.payable_id
 union all select case when pr.order_line_id is null then 'shipping.refund.confirmed' else 'customer.refund.confirmed' end,'refund_operation',op.id,'refund:'||op.id,(jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'provider_effect_key',op.provider_effect_key)||case when pr.order_line_id is null then jsonb_build_object('order_id',b.order_id::text,'obligation_id',b.id::text) else jsonb_build_object('order_line_key',pr.order_line_id::text) end) from loxada_merch.refund_confirmation c join loxada_merch.refund_operation op on op.id=c.operation_id join loxada_merch.refund_proposal pr on pr.id=op.proposal_id join loxada_merch.obligation b on b.id=op.obligation_id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-ce.value_delta_minor)::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sl.quantity::text,'unit','each') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sh.id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',ce.value_delta_minor::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sm.delta::text,'unit','each') from loxada_merch.stock_movement sm join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id join loxada_merch.customer_return rt on rt.id=sm.return_id join loxada_merch.shipment_line sl on sl.order_line_id=rt.order_line_id
 union all select 'sale.adjustment.recorded','sale_adjustment',sa.refund_operation_id,'sale-adjustment:'||sa.refund_operation_id,jsonb_build_object('currency','PHP','refund_key',sa.refund_operation_id::text,'fulfillment_line_id',sa.shipment_line_id::text,'reduction_minor',sa.reduction_minor::text) from loxada_merch.sale_adjustment sa
 union all select 'shipment.line.shortfall_resolved','shipment_line',dl.shipment_line_id,'shortfall:'||dl.shipment_line_id,jsonb_build_object('currency','PHP','order_line_id',sl.order_line_id::text,'shipment_line_id',dl.shipment_line_id::text,'stock_movement_id',sm.id::text,'received_quantity',dl.received_quantity::text,'missing_quantity',dl.missing_quantity::text,'received_minor',dl.received_minor::text,'missing_minor',dl.missing_minor::text,'received_cost_minor',dl.received_cost_minor::text,'missing_cost_minor',dl.missing_cost_minor::text,'refund_key',coalesce((select op.id::text from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_operation op on op.proposal_id=sr.proposal_id and op.state='confirmed' where sr.shipment_line_id=dl.shipment_line_id),'none'),'unit','each') from loxada_merch.delivery_shortfall_line dl join loxada_merch.delivery_shortfall ds on ds.order_id=dl.order_id and ds.completed_at is not null join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id
 ), matched as (
 select coalesce(x.event_type,o.event_type) family,x.effect_key expected_key,o.effect_key actual_key,
 (x.event_type,x.entity_type,x.entity_id,x.payload) is not distinct from (o.event_type,o.entity_type,o.entity_id,o.payload) exact
 from expected x full join loxada_merch.outbox o on o.effect_key=x.effect_key
 ), stats as (
 select family,count(*) filter(where expected_key is not null) expected_count,count(*) filter(where actual_key is not null) actual_count,count(*) filter(where actual_key is null) missing_count,count(*) filter(where expected_key is null) orphan_count,count(*) filter(where expected_key is not null and actual_key is not null and not exact) mismatch_count from matched group by family
 ), structural as (
 select
 (select count(*) from loxada_merch.stock_movement sm where not exists(select 1 from loxada_merch.inventory_cost_entry ce where ce.movement_id=sm.id and ce.sku_id=sm.sku_id and ce.quantity_delta=sm.delta)) missing_cost,
 (select count(*) from loxada_merch.receipt r where not exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id)) missing_payable,
 (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id join loxada_merch.order_line l on l.id=sl.order_line_id where not exists(select 1 from loxada_merch.stock_movement sm where sm.shipment_id=sh.id and sm.sku_id=l.sku_id and sm.delta=-sl.quantity)) missing_dispatch_movement,
 (select count(*) from loxada_merch.refund_operation op join loxada_merch.refund_proposal p on p.id=op.proposal_id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id where op.state='confirmed' and coalesce(loxada_merch.recognized_quantity(p.order_line_id),0)>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id)) missing_sale_classification
 )
 select jsonb_build_object('complete',not exists(select 1 from stats where missing_count+orphan_count+mismatch_count>0) and missing_cost+missing_payable+missing_dispatch_movement+missing_sale_classification=0,'families',coalesce((select jsonb_agg(to_jsonb(s) order by family) from stats s),'[]'),'missing_cost',missing_cost,'missing_payable',missing_payable,'missing_dispatch_movement',missing_dispatch_movement,'missing_sale_classification',missing_sale_classification) from structural
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.dispatch_block_reason(p_order uuid)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select case
 when exists(select 1 from loxada_merch.paid_cancellation pc where pc.order_id=p_order and pc.state in('requested','approved')) then 'cancellation_review'
 when exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=p_order and (p.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=p.id))) then 'financial_remedy'
 when exists(select 1 from loxada_merch.order_line l where l.order_id=p_order and not loxada_merch.has_right(l.sku_id,'distribution')) then 'rights_review'
 when exists(select 1 from loxada_merch.order_line l where l.order_id=p_order and loxada_merch.stock_count_hold(l.sku_id)) then 'inventory_review'
 else null end
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.require_product_media(p_sku uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 perform 1 from loxada_merch.sku where id=p_sku for update;
 if loxada_merch.stock_count_hold(p_sku) then raise exception 'inventory count discrepancy requires review';end if;
 if not loxada_merch.product_media_ready(p_sku) then raise exception 'publish a reviewed product image before offering this item';end if;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.confirm_sandbox_charge(p_order uuid, p_effect text, p_amount bigint)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;m money_event;result uuid;op payment_operation;
begin
 select * into strict o from customer_order where id=p_order for update;
 select * into strict op from payment_operation where order_id=p_order for update;
 if not exists(select 1 from loxada_link.local_identity where singleton and environment='classroom') then raise exception 'sandbox only';end if;
 if op.requested_minor<>p_amount or op.currency<>'PHP' or op.effect_key<>p_effect then raise exception 'payment operation mismatch';end if;
 select * into m from money_event where provider_account_key='classroom-sandbox' and provider_effect_id=p_effect;
 if found then if (m.order_id,m.signed_minor) is distinct from (p_order,p_amount) then raise exception 'provider effect conflict';end if;return m.id;end if;
 if op.state<>'requested' or o.state<>'awaiting_payment' or o.expires_at<=clock_timestamp() or o.total_minor<>p_amount then raise exception 'charge requires reconciliation';end if;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  perform 1 from stock where sku_id=c.sku_id for update;
  if loxada_merch.stock_count_hold(c.sku_id) then raise exception 'inventory count discrepancy requires review';end if;
  if c.state<>'reserved' then raise exception 'claim not reserved';end if;
  update stock set reserved=reserved-c.quantity,allocated=allocated+c.quantity where sku_id=c.sku_id;
 end loop;
 update stock_claim set state='allocated' where order_id=p_order;
 insert into money_event(provider_account_key,provider_effect_id,order_id,signed_minor,currency) values('classroom-sandbox',p_effect,p_order,p_amount,'PHP') returning id into result;
 insert into money_allocation select result,id,amount_minor from obligation where order_id=p_order;
 if (select sum(amount_minor) from money_allocation where event_id=result) is distinct from p_amount then raise exception 'allocation mismatch';end if;
 insert into payment_attempt(operation_id,outcome,provider_effect_key) values(op.id,'confirmed',p_effect);
 update payment_operation set state='confirmed',money_event_id=result,resolved_at=clock_timestamp() where id=op.id;
 update customer_order set state='paid' where id=p_order;
 insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('money.verified','money_event',result,'money:'||result,jsonb_build_object('provider_account_key','classroom-sandbox','provider_effect_id',p_effect,'kind','charge','signed_minor',p_amount::text,'currency','PHP'));
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_catalog(p_search text DEFAULT ''::text, p_category text DEFAULT ''::text, p_min_minor bigint DEFAULT NULL::bigint, p_max_minor bigint DEFAULT NULL::bigint, p_cursor jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; search_value text;category_value text;scope jsonb;last_name text;last_id uuid; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 search_value:=lower(trim(coalesce(p_search,'')));category_value:=trim(coalesce(p_category,''));
 if length(search_value)>120 or length(category_value)>100 or coalesce(p_min_minor,0)<0 or coalesce(p_max_minor,0)<0 or (p_min_minor is not null and p_max_minor is not null and p_min_minor>p_max_minor) then raise exception 'invalid filter';end if;
 scope:=jsonb_build_object('search',search_value,'category',category_value,'min',p_min_minor,'max',p_max_minor);
 if p_cursor is not null then
 if jsonb_typeof(p_cursor) is distinct from 'object' or length(p_cursor::text)>1200 or p_cursor->'scope' is distinct from scope or coalesce(length(p_cursor->>'name'),0)=0 or p_cursor->>'id' is null then raise exception 'invalid cursor';end if;
 last_name:=p_cursor->>'name';last_id:=(p_cursor->>'id')::uuid;
 end if;
 with eligible as (
 select s.id,s.name,s.category,s.description,s.product_id,s.variant_label,s.size_label,p.franchise,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
 from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_catalog_v2(p_search text DEFAULT ''::text, p_category text DEFAULT ''::text, p_min_minor bigint DEFAULT NULL::bigint, p_max_minor bigint DEFAULT NULL::bigint, p_cursor jsonb DEFAULT NULL::jsonb, p_franchise text DEFAULT ''::text, p_size text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; search_value text;category_value text;scope jsonb;franchise_value text;size_value text;last_name text;last_id uuid; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
 search_value:=lower(trim(coalesce(p_search,'')));category_value:=trim(coalesce(p_category,''));franchise_value:=trim(coalesce(p_franchise,''));size_value:=trim(coalesce(p_size,''));
 if length(search_value)>120 or length(category_value)>100 or length(franchise_value)>150 or length(size_value)>100 or coalesce(p_min_minor,0)<0 or coalesce(p_max_minor,0)<0 or (p_min_minor is not null and p_max_minor is not null and p_min_minor>p_max_minor) then raise exception 'invalid filter';end if;
 scope:=jsonb_build_object('search',search_value,'category',category_value,'min',p_min_minor,'max',p_max_minor,'franchise',franchise_value,'size',size_value);
 if p_cursor is not null then
 if jsonb_typeof(p_cursor) is distinct from 'object' or length(p_cursor::text)>1200 or p_cursor->'scope' is distinct from scope or coalesce(length(p_cursor->>'name'),0)=0 or p_cursor->>'id' is null then raise exception 'invalid cursor';end if;
 last_name:=p_cursor->>'name';last_id:=(p_cursor->>'id')::uuid;
 end if;
 with eligible as (
 select s.id,s.name,s.category,s.description,s.product_id,s.variant_label,s.size_label,p.franchise,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text) order by m.published_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id and m.published_at is not null and m.withdrawn_at is null and loxada_merch.has_right(s.id,'promotion')),'[]') media,o.id offer_id,o.unit_minor,true available,lower(s.name) sort_name
 from loxada_merch.sku s join loxada_merch.product p on p.id=s.product_id join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id
 where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and st.on_hand-st.reserved-st.allocated>0
 ), page as (
 select * from eligible e where
 (search_value='' or position(search_value in lower(e.name||' '||coalesce(e.description,'')||' '||coalesce(e.franchise,'')||' '||coalesce(e.size_label,'')))>0)
 and (category_value='' or e.category=category_value) and (franchise_value='' or e.franchise=franchise_value) and (size_value='' or e.size_label=size_value)
 and (p_min_minor is null or e.unit_minor>=p_min_minor) and (p_max_minor is null or e.unit_minor<=p_max_minor)
 and (last_id is null or (e.sort_name,e.id)>(last_name,last_id)) order by e.sort_name,e.id limit 25
 ), visible as (select * from page order by sort_name,id limit 24)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v)-'sort_name' order by sort_name,id) from visible v),'[]'),'categories',coalesce((select jsonb_agg(category order by category) from (select distinct category from eligible where category is not null) cats),'[]'),'franchises',coalesce((select jsonb_agg(franchise order by franchise) from (select distinct franchise from eligible where franchise is not null) f),'[]'),'sizes',coalesce((select jsonb_agg(size_label order by size_label) from (select distinct size_label from eligible where size_label is not null) sz),'[]'),'next',case when (select count(*) from page)>24 then (select jsonb_build_object('scope',scope,'name',sort_name,'id',id) from visible order by sort_name desc,id desc limit 1) end) into result;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_workspace(p_section text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 case p_section
 when 'products' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,p.name,p.category,p.franchise,p.description,coalesce((select jsonb_agg(jsonb_build_object('id',s.id,'code',s.code,'variant_label',s.variant_label,'size_label',s.size_label) order by s.variant_label) from loxada_merch.sku s where s.product_id=p.id),'[]') variants from loxada_merch.product p order by p.name,p.id limit 200) x;
 when 'catalog' then
  if a.role='buyer' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and loxada_merch.product_media_ready(s.id) and not loxada_merch.stock_count_hold(s.id) and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,loxada_merch.product_media_ready(s.id) media_ready,o.id offer_id,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,st.revision stock_revision,(select jsonb_build_object('id',ic.id,'state',ic.state,'expected_on_hand',ic.expected_on_hand,'observed_on_hand',ic.observed_on_hand,'counted_at',ic.counted_at,'stock_revision',ic.stock_revision) from loxada_merch.inventory_count ic where ic.sku_id=s.id order by ic.counted_at desc,ic.id desc limit 1) inventory_count,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select id,unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,ss.confirmed_at,case when ss.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.routine_cancel_terms(o.routine_cancel_policy_id) routine_cancel_terms,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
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
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.product_media_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,loxada_merch.routine_cancel_terms(q.routine_cancel_policy_id) routine_cancel_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_work_queue()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(w) order by priority),'[]') into result from (
 select 1 priority,'quotes' section,'Review supplier quotations' name,count(*) quantity from loxada_merch.supplier_quote q where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp()
 union all select 2,'quotes','Bind accepted authorized commitments',count(*) from loxada_merch.supplier_quote q join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.authority_evidence e on e.id=i.hold_id where i.state='granted' and q.supplier_decision='accepted' and q.valid_until>clock_timestamp() and e.expires_at>clock_timestamp()
 union all select 3,'catalog','Reconcile inventory counts',count(*) from loxada_merch.inventory_count where state='discrepancy'
 union all select 3,'supply','Inspect incoming shipments',count(*) from loxada_merch.supply_delivery where inspected_at is null
 union all select 4,'orders','Pick and pack paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and not loxada_merch.preparation_complete(id)
 union all select 4,'orders','Dispatch packed orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null and loxada_merch.preparation_complete(id)
 union all select 4,'orders','Review held paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is not null
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched' and not loxada_merch.has_delivery_discrepancy(id)
 union all select 5,'orders','Resolve delivery discrepancies',count(*) from loxada_merch.customer_order where state='dispatched' and loxada_merch.has_delivery_discrepancy(id)
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'settlement','Settle invoiced supplier payables',count(*) from loxada_merch.supplier_payable p join loxada_merch.supplier_invoice i on i.payable_id=p.id where p.due_on<=(clock_timestamp() at time zone 'Asia/Manila')::date and not exists(select 1 from loxada_merch.supplier_settlement s where s.payable_id=p.id)
 union all select 8,'finance','Confirm requested classroom refunds',count(*) from loxada_merch.refund_operation where state='requested' and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled)
 union all select 9,'finance','Assess exceptional refund requests',count(*) from loxada_merch.refund_proposal pr where pr.state='awaiting_independent_review' and pr.proposed_by<>a.id and not exists(select 1 from loxada_merch.refund_assessment r where r.proposal_id=pr.id) and exists(select 1 from loxada_merch.finance_review_delegation d where d.staff_id=a.id and d.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id))
 ) w where quantity>0;
 return result;
end$function$;;
