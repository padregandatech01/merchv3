-- P09/I18: no-charge same-SKU replacement of an inspected returned item.
create table loxada_merch.replacement(
 id uuid primary key,return_id uuid not null references loxada_merch.customer_return(id),case_id uuid not null references loxada_merch.customer_case(id),
 order_line_id uuid not null references loxada_merch.order_line(id),terms_id uuid not null references loxada_merch.customer_terms(id),
 sku_id uuid not null references loxada_merch.sku(id),quantity bigint not null check(quantity>0),
 state text not null check(state in('offered','accepted','allocated','picked','packed','dispatched','delivered','declined','cancelled')),
 policy_evidence text not null check(length(trim(policy_evidence)) between 1 and 500),
 proposed_by uuid not null references loxada_merch.account(id),proposed_at timestamptz not null default clock_timestamp());
create unique index replacement_active_return on loxada_merch.replacement(return_id) where state not in('declined','cancelled');
create table loxada_merch.replacement_step(
 replacement_id uuid not null references loxada_merch.replacement(id),action text not null check(action in('accept','decline','allocate','pick','pack','dispatch','cancel')),
 actor_id uuid not null references loxada_merch.account(id),evidence text not null check(length(trim(evidence)) between 1 and 500),quantity bigint not null check(quantity>0),
 recorded_at timestamptz not null default clock_timestamp(),primary key(replacement_id,action));
create table loxada_merch.replacement_receipt(
 id uuid primary key,replacement_id uuid not null references loxada_merch.replacement(id),received_quantity bigint not null check(received_quantity>=0),
 evidence text not null check(length(trim(evidence)) between 1 and 500),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp());
create table loxada_merch.replacement_case_resolution(case_id uuid primary key references loxada_merch.customer_case(id),buyer_id uuid not null references loxada_merch.account(id),acknowledged_at timestamptz not null default clock_timestamp());
-- Physical recovery after a permanent delivery shortfall; financial outcome remains untouched.
create table loxada_merch.recovered_stock(
 id uuid primary key,shipment_line_id uuid not null references loxada_merch.delivery_shortfall_line(shipment_line_id),
 received_quantity bigint not null check(received_quantity>0),sellable_quantity bigint not null check(sellable_quantity>=0),
 quarantined_quantity bigint not null check(quarantined_quantity>=0),disposed_quantity bigint not null check(disposed_quantity>=0),
 evidence text not null check(length(trim(evidence)) between 1 and 500),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp(),
 check(sellable_quantity+quarantined_quantity+disposed_quantity=received_quantity));
alter table loxada_merch.replacement enable row level security;
alter table loxada_merch.replacement_step enable row level security;
alter table loxada_merch.replacement_receipt enable row level security;
alter table loxada_merch.replacement_case_resolution enable row level security;
alter table loxada_merch.recovered_stock enable row level security;
revoke all on loxada_merch.replacement,loxada_merch.replacement_step,loxada_merch.replacement_receipt,loxada_merch.replacement_case_resolution,loxada_merch.recovered_stock from public,anon,authenticated,service_role;
alter table loxada_merch.stock_movement add column replacement_id uuid unique references loxada_merch.replacement(id),add column recovery_id uuid unique references loxada_merch.recovered_stock(id);
alter table loxada_merch.stock_movement drop constraint stock_movement_check,add check(num_nonnulls(receipt_id,shipment_id,return_id,count_id,replacement_id,recovery_id)=1 and ((receipt_id is not null or return_id is not null or recovery_id is not null) and delta>0 or (shipment_id is not null or count_id is not null or replacement_id is not null) and delta<0));
create function loxada_merch.active_replacement_for_line(p_line uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.replacement where order_line_id=p_line and state not in('declined','cancelled'))
$$;
create function loxada_merch.replacement_case_ready(p_case uuid) returns boolean language sql stable set search_path=pg_catalog as $$
 select exists(select 1 from loxada_merch.replacement where case_id=p_case and state='delivered')
 and not exists(select 1 from loxada_merch.replacement where case_id=p_case and state not in('delivered','declined','cancelled'))
 and not exists(select 1 from loxada_merch.customer_return rt where rt.case_id=p_case and rt.state<>'declined' and (rt.state<>'inspected' or not exists(select 1 from loxada_merch.return_disposition d where d.return_id=rt.id) or (rt.eligible_quantity>0 and not exists(select 1 from loxada_merch.replacement r where r.return_id=rt.id and r.state='delivered' and r.quantity=rt.eligible_quantity))))
 and not exists(select 1 from loxada_merch.refund_proposal p where p.case_id=p_case and (p.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=p.id)))
 and not exists(select 1 from loxada_merch.paid_cancellation pc where pc.case_id=p_case and pc.state in('requested','approved'))
 and not exists(select 1 from loxada_merch.delivery_shortfall ds where ds.case_id=p_case and ds.completed_at is null)
$$;
revoke all on function loxada_merch.active_replacement_for_line(uuid),loxada_merch.replacement_case_ready(uuid) from public,anon,authenticated,service_role;
create function public.merch_replacement_command(p_action text,p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;c loxada_merch.customer_case;o loxada_merch.customer_order;l loxada_merch.order_line;rt loxada_merch.customer_return;r loxada_merch.replacement;step loxada_merch.replacement_step;obs loxada_merch.replacement_receipt;k uuid;ck uuid;ev text;qty bigint;target text;prior bigint;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in('administrator','buyer') or jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>6000 then raise exception 'not authorized or invalid' using errcode='42501';end if;
 ev:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='propose_replacement' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select case_id into strict ck from loxada_merch.customer_return where id=(p_data->>'id')::uuid;
 elsif p_action='resolve_replacement_case' then ck:=(p_data->>'id')::uuid;
 else select case_id into strict ck from loxada_merch.replacement where id=(p_data->>'id')::uuid;end if;
 select * into strict c from loxada_merch.customer_case where id=ck and (a.role='administrator' or buyer_id=a.id) for update;
 select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
 if p_action='resolve_replacement_case' then
 if a.role<>'buyer' then raise exception 'buyer acknowledgement required' using errcode='42501';end if;
 if exists(select 1 from loxada_merch.replacement_case_resolution where case_id=c.id and buyer_id=a.id) then return c.id;end if;
 if c.state='resolved' or not loxada_merch.replacement_case_ready(c.id) then raise exception 'replacement obligations remain';end if;
 insert into loxada_merch.replacement_case_resolution(case_id,buyer_id) values(c.id,a.id);
 update loxada_merch.customer_case set state='resolved',updated_at=clock_timestamp() where id=c.id;return c.id;
 elsif p_action='propose_replacement' then
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid and case_id=c.id for update;
 select * into strict l from loxada_merch.order_line where id=rt.order_line_id and order_id=o.id for update;
 qty:=(p_data->>'quantity')::bigint;
 select * into r from loxada_merch.replacement where id=k;
 if found then if (r.return_id,r.quantity,r.policy_evidence,r.proposed_by) is distinct from (rt.id,qty,ev,a.id) then raise exception 'replacement replay conflict';end if;return k;end if;
 if k is null or c.state='resolved' or c.reason not in('damaged','wrong_item') or o.state not in('delivered','partially_delivered') or o.customer_terms_id is null or rt.state<>'inspected' or qty is null or qty<=0 or qty<>rt.eligible_quantity or coalesce(length(ev),0) not between 1 and 500 or not exists(select 1 from loxada_merch.return_disposition where return_id=rt.id) then raise exception 'review actual accepted terms and inspected return scope';end if;
 if loxada_merch.active_replacement_for_line(l.id) or exists(select 1 from loxada_merch.refund_proposal pr where pr.order_line_id=l.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id))) then raise exception 'line already has financial or replacement remedy';end if;
 insert into loxada_merch.replacement(id,return_id,case_id,order_line_id,terms_id,sku_id,quantity,state,policy_evidence,proposed_by) values(k,rt.id,c.id,l.id,o.customer_terms_id,l.sku_id,qty,'offered',ev,a.id);
 update loxada_merch.customer_case set state='awaiting_customer',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict r from loxada_merch.replacement where id=(p_data->>'id')::uuid and case_id=c.id for update;
 if p_action='record_replacement_receipt' then
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 qty:=(p_data->>'quantity')::bigint;
 select * into obs from loxada_merch.replacement_receipt where id=k;
 if found then if (obs.replacement_id,obs.received_quantity,obs.evidence,obs.recorded_by) is distinct from (r.id,qty,ev,a.id) then raise exception 'receipt replay conflict';end if;return r.id;end if;
 select coalesce(max(received_quantity),0) into prior from loxada_merch.replacement_receipt where replacement_id=r.id;
 if c.state='resolved' or r.state<>'dispatched' or k is null or qty is null or qty<prior or qty>r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual cumulative replacement receipt required';end if;
 insert into loxada_merch.replacement_receipt(id,replacement_id,received_quantity,evidence,recorded_by) values(k,r.id,qty,ev,a.id);
 if qty=r.quantity then update loxada_merch.replacement set state='delivered' where id=r.id;end if;
 update loxada_merch.customer_case set state=case when qty=r.quantity then 'awaiting_customer' else 'investigating' end,updated_at=clock_timestamp() where id=c.id;return r.id;
 end if;
 if p_action in('accept','decline') then if a.role<>'buyer' then raise exception 'buyer decision required' using errcode='42501';end if;
 else if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;end if;
 qty:=case when p_action in('pick','pack') then (p_data->>'quantity')::bigint else r.quantity end;
 if qty is distinct from r.quantity or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact replacement quantity and evidence required';end if;
 select * into step from loxada_merch.replacement_step where replacement_id=r.id and action=p_action;
 if found then if (step.actor_id,step.evidence,step.quantity) is distinct from (a.id,ev,qty) then raise exception 'replacement step replay conflict';end if;return r.id;end if;
 if c.state='resolved' then raise exception 'case closed';end if;
 if p_action='accept' and r.state='offered' then target:='accepted';
 elsif p_action='decline' and r.state='offered' then target:='declined';
 elsif p_action='allocate' and r.state='accepted' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
 if not found then raise exception 'replacement stock unavailable';end if;target:='allocated';
 elsif p_action='pick' and r.state='allocated' then target:='picked';
 elsif p_action='pack' and r.state='picked' then target:='packed';
 elsif p_action='dispatch' and r.state='packed' then
 perform loxada_merch.require_distribution(r.sku_id);
 if loxada_merch.stock_count_hold(r.sku_id) then raise exception 'stock discrepancy';end if;
 update loxada_merch.stock set allocated=allocated-r.quantity,on_hand=on_hand-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;
 if not found then raise exception 'replacement allocation missing';end if;
 insert into loxada_merch.stock_movement(sku_id,replacement_id,delta) values(r.sku_id,r.id,-r.quantity);target:='dispatched';
 elsif p_action='cancel' and r.state in('offered','accepted','allocated','picked','packed') then
 if r.state in('allocated','picked','packed') then
 perform 1 from loxada_merch.sku where id=r.sku_id for update;
 update loxada_merch.stock set allocated=allocated-r.quantity where sku_id=r.sku_id and allocated>=r.quantity;if not found then raise exception 'replacement allocation missing';end if;end if;
 target:='cancelled';
 else raise exception 'replacement step not eligible';end if;
 insert into loxada_merch.replacement_step(replacement_id,action,actor_id,evidence,quantity) values(r.id,p_action,a.id,ev,qty);
 update loxada_merch.replacement set state=target where id=r.id;
 update loxada_merch.customer_case set state='investigating',updated_at=clock_timestamp() where id=c.id;return r.id;
end$$;
create function public.merch_recover_stock(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;dl loxada_merch.delivery_shortfall_line;r loxada_merch.recovered_stock;sku_key uuid;o uuid;k uuid;qty bigint;sell bigint;quar bigint;disp bigint;ev text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 k:=(p_data->>'key')::uuid;qty:=(p_data->>'quantity')::bigint;sell:=(p_data->>'sellable')::bigint;quar:=(p_data->>'quarantined')::bigint;disp:=(p_data->>'disposed')::bigint;ev:=trim(p_data->>'evidence');
 if k is null or qty is null or qty<=0 or sell is null or quar is null or disp is null or least(sell,quar,disp)<0 or sell+quar+disp<>qty or coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual inspected recovered quantities required';end if;
 select order_id into strict o from loxada_merch.delivery_shortfall_line where shipment_line_id=(p_data->>'line')::uuid and order_id=(p_data->>'id')::uuid;
 perform 1 from loxada_merch.customer_order where id=o for update;
 select * into strict dl from loxada_merch.delivery_shortfall_line where order_id=o and shipment_line_id=(p_data->>'line')::uuid for update;
 select * into r from loxada_merch.recovered_stock where id=k;
 if found then if (r.shipment_line_id,r.received_quantity,r.sellable_quantity,r.quarantined_quantity,r.disposed_quantity,r.evidence,r.recorded_by) is distinct from (dl.shipment_line_id,qty,sell,quar,disp,ev,a.id) then raise exception 'recovery replay conflict';end if;return k;end if;
 if not exists(select 1 from loxada_merch.delivery_shortfall where order_id=o and completed_at is not null) or qty+coalesce((select sum(received_quantity) from loxada_merch.recovered_stock where shipment_line_id=dl.shipment_line_id),0)>dl.missing_quantity then raise exception 'recovery exceeds reconciled missing scope';end if;
 select l.sku_id into strict sku_key from loxada_merch.shipment_line sl join loxada_merch.order_line l on l.id=sl.order_line_id where sl.id=dl.shipment_line_id;
 perform 1 from loxada_merch.sku where id=sku_key for update;
 insert into loxada_merch.recovered_stock(id,shipment_line_id,received_quantity,sellable_quantity,quarantined_quantity,disposed_quantity,evidence,recorded_by) values(k,dl.shipment_line_id,qty,sell,quar,disp,ev,a.id);
 if sell>0 then
 update loxada_merch.stock set on_hand=on_hand+sell where sku_id=sku_key;if not found then raise exception 'stock missing';end if;
 insert into loxada_merch.stock_movement(sku_id,recovery_id,delta) values(sku_key,k,sell);
 end if;
 return k;
end$$;
revoke all on function public.merch_replacement_command(text,jsonb),public.merch_recover_stock(jsonb) from public,anon,service_role;
grant execute on function public.merch_replacement_command(text,jsonb),public.merch_recover_stock(jsonb) to authenticated;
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
 elsif new.shipment_id is not null or new.count_id is not null or new.replacement_id is not null then
 if pool.quantity< -new.delta then raise exception 'insufficient costed stock';end if;
 delta_value:=-floor(pool.value_minor::numeric*(-new.delta)/pool.quantity)::bigint;
 elsif new.recovery_id is not null then
 select dl.shipment_line_id,dl.missing_quantity,dl.missing_cost_minor into strict fulfillment_id,original_qty,original_cost from loxada_merch.recovered_stock rs join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=rs.shipment_line_id where rs.id=new.recovery_id and rs.sellable_quantity=new.delta;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.recovered_stock rs on rs.id=sm.recovery_id where rs.shipment_line_id=fulfillment_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'recovery exceeds missing cost scope';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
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
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',new.id,'stock:'||new.id,jsonb_build_object('currency','PHP','movement_kind',case when new.receipt_id is not null then 'receipt' when new.return_id is not null then 'return' when new.count_id is not null then 'count_loss' when new.replacement_id is not null then 'replacement_dispatch' when new.recovery_id is not null then 'recovery' else 'dispatch' end,'quantity',new.delta::text,'sku_id',new.sku_id::text,'source_record_key',coalesce(new.receipt_id,new.shipment_id,new.return_id,new.count_id,new.replacement_id,new.recovery_id)::text,'unit','each'));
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
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null then 'return' when m.count_id is not null then 'count_loss' when m.replacement_id is not null then 'replacement_dispatch' when m.recovery_id is not null then 'recovery' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id,m.count_id,m.replacement_id,m.recovery_id)::text,'unit','each') from loxada_merch.stock_movement m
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
CREATE OR REPLACE FUNCTION public.merch_remedy_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;l loxada_merch.order_line;o loxada_merch.customer_order;rt loxada_merch.customer_return;pr loxada_merch.refund_proposal;k uuid;qty bigint;msg text;amount_value bigint;ob uuid;charge uuid;paid bigint;cap bigint;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid remedy input';end if;
 msg:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='request_return' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and buyer_id=a.id and state<>'resolved' for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select * into strict o from loxada_merch.customer_order where id=l.order_id and buyer_id=a.id and state in ('delivered','partially_delivered');
  qty:=(p_data->>'quantity')::bigint;
  select * into rt from loxada_merch.customer_return where id=k;
  if found then if (rt.case_id,rt.order_line_id,rt.buyer_id,rt.requested_quantity,rt.request_reason) is distinct from (c.id,l.id,a.id,qty,msg) then raise exception 'return replay conflict';end if;return k;end if;
  if qty is null or qty<=0 or qty+coalesce((select sum(case when state in('received','inspected') then received_quantity else requested_quantity end) from loxada_merch.customer_return where order_line_id=l.id and state<>'declined'),0) >coalesce(loxada_merch.recognized_quantity(l.id),0) then raise exception 'return exceeds delivered line';end if;
  insert into loxada_merch.customer_return(id,case_id,order_line_id,buyer_id,requested_quantity,request_reason) values(k,c.id,l.id,a.id,qty,msg);return k;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='propose_refund' then
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and state<>'resolved' for update;
  select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select m.id,obligation.id,ma.amount_minor into strict charge,ob,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id join loxada_merch.obligation obligation on obligation.id=ma.obligation_id where m.order_id=c.order_id and m.signed_minor>0 and obligation.order_line_id=l.id;
  if exists(select 1 from loxada_merch.delivery_shortfall ds where ds.order_id=o.id and ds.completed_at is null) then raise exception 'use the scoped shortfall refund workflow';end if;
  if loxada_merch.active_replacement_for_line(l.id) then raise exception 'replacement remedy requires reconciliation before refund';end if;
  amount_value:=(p_data->>'cost')::bigint;
  if nullif(p_data->>'return_id','') is not null then
   select * into strict rt from loxada_merch.customer_return where id=(p_data->>'return_id')::uuid and case_id=c.id and order_line_id=l.id and state='inspected';
   cap:=least(paid,rt.eligible_quantity*l.unit_minor);
  else cap:=paid;end if;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.order_line_id,pr.return_id,pr.amount_minor,pr.evidence,pr.proposed_by) is distinct from (c.id,l.id,rt.id,amount_value,msg,a.id) then raise exception 'refund proposal replay conflict';end if;return k;end if;
  if amount_value is null or amount_value<=0 or amount_value>cap or amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob and state<>'withdrawn'),0)>paid then raise exception 'refund exceeds original allocation';end if;
  if rt.id is not null and amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where return_id=rt.id and state<>'withdrawn'),0)>cap then raise exception 'refund exceeds inspected quantity';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,return_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by)
  values(k,c.id,l.id,rt.id,charge,ob,amount_value,'PHP',msg,encode(sha256(convert_to(jsonb_build_object('case',c.id,'line',l.id,'return',rt.id,'charge',charge,'obligation',ob,'amount_minor',amount_value,'currency','PHP','evidence',msg)::text,'UTF8')),'hex'),a.id);
  update loxada_merch.customer_case set state='escalated',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid for update;
 if coalesce(length(msg),0) not between 1 and 2000 then raise exception 'evidence required';end if;
 if p_action in ('authorize_return','decline_return') then
  if rt.state<>'requested' then raise exception 'return already decided';end if;
  update loxada_merch.customer_return set state=case when p_action='authorize_return' then 'authorized' else 'declined' end,decision_by=a.id,decision_at=clock_timestamp(),policy_evidence=msg where id=rt.id;
 elsif p_action='receive_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'authorized' or qty is null or qty<0 or qty>rt.requested_quantity then raise exception 'invalid physical receipt';end if;
  update loxada_merch.customer_return set state='received',received_quantity=qty,received_by=a.id,received_at=clock_timestamp(),receipt_evidence=msg where id=rt.id;
 elsif p_action='inspect_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'received' or qty is null or qty<0 or qty>rt.received_quantity then raise exception 'invalid inspection';end if;
  -- Physical goods remain segregated pending disposition. No automatic restock or cash.
  update loxada_merch.customer_return set state='inspected',eligible_quantity=qty,inspected_by=a.id,inspected_at=clock_timestamp(),inspection_evidence=msg where id=rt.id;
 else raise exception 'invalid action';end if;
 return rt.id;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.nonfinancial_resolution_eligible(p_case uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select exists(select 1 from loxada_merch.customer_case c join loxada_merch.customer_order o on o.id=c.order_id join loxada_merch.payment_operation po on po.order_id=o.id and po.state='confirmed' join loxada_merch.money_event m on m.id=po.money_event_id and m.order_id=o.id and m.signed_minor=o.total_minor and m.currency=o.currency
 where c.id=p_case and o.state='delivered' and not exists(select 1 from loxada_merch.replacement r where r.case_id=c.id and r.state not in('declined','cancelled'))
 and not loxada_merch.has_delivery_discrepancy(o.id)
 and not exists(select 1 from loxada_merch.paid_cancellation pc where pc.order_id=o.id and pc.state in('requested','approved'))
 and not exists(select 1 from loxada_merch.delivery_shortfall ds where ds.order_id=o.id and ds.completed_at is null)
 and not exists(select 1 from loxada_merch.customer_return r join loxada_merch.customer_case rc on rc.id=r.case_id left join loxada_merch.return_disposition rd on rd.return_id=r.id where rc.order_id=o.id and r.state<>'declined' and (r.state<>'inspected' or rd.return_id is null))
 and not exists(select 1 from loxada_merch.refund_proposal pr join loxada_merch.customer_case rc on rc.id=pr.case_id where rc.order_id=o.id and (pr.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=pr.id)))
 and not exists(select 1 from loxada_merch.obligation ob where ob.order_id=o.id and not exists(select 1 from loxada_merch.money_allocation ma where ma.obligation_id=ob.id and ma.event_id=m.id and ma.amount_minor=ob.amount_minor)))
$function$;
CREATE OR REPLACE FUNCTION loxada_merch.refund_case_complete(p_case uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog'
AS $function$
 select not exists(select 1 from loxada_merch.replacement r where r.case_id=p_case and r.state not in('declined','cancelled')) and exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.refund_operation o on o.proposal_id=p.id join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and o.state='confirmed')
 and not exists(select 1 from loxada_merch.refund_proposal p left join loxada_merch.refund_operation o on o.proposal_id=p.id left join loxada_merch.refund_confirmation cf on cf.operation_id=o.id where p.case_id=p_case and p.state<>'withdrawn' and (o.state is distinct from 'confirmed' or cf.operation_id is null))
 and not exists(select 1 from loxada_merch.customer_return r left join loxada_merch.return_disposition d on d.return_id=r.id where r.case_id=p_case and r.state<>'declined' and (r.state<>'inspected' or d.return_id is null))
 and not exists(select 1 from loxada_merch.paid_cancellation pc where pc.case_id=p_case and pc.state in('requested','approved'))
 and not exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.refund_operation op on op.proposal_id=p.id and op.state='confirmed' join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id where p.case_id=p_case and coalesce(loxada_merch.recognized_quantity(p.order_line_id),0)>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id))
 and not exists(select 1 from loxada_merch.delivery_shortfall s where s.case_id=p_case and s.completed_at is null)
$function$;
CREATE OR REPLACE FUNCTION public.merch_case_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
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
  if a.role='buyer' then update loxada_merch.case_nonfinancial_resolution set superseded_at=clock_timestamp(),superseded_by=a.id where case_id=c.id and superseded_at is null and acknowledged_at is null;end if;
  update loxada_merch.customer_case set updated_at=clock_timestamp(),state=case when state='awaiting_customer' and a.role='buyer' then 'investigating' else state end where id=c.id;
  return result;
 elsif p_action='update_case' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  target:=p_data->>'state';msg:=trim(p_data->>'message');
  if c.state='resolved' then raise exception 'case resolved';end if;
  if target not in ('investigating','awaiting_customer','escalated','resolved') then raise exception 'invalid state';end if;
  if target='resolved' and exists(select 1 from loxada_merch.case_nonfinancial_resolution where case_id=c.id and superseded_at is null and acknowledged_at is null) and not loxada_merch.refund_case_complete(c.id) then raise exception 'buyer acknowledgement of resolution required';end if;
  if target='resolved' and exists(select 1 from loxada_merch.replacement r where r.case_id=c.id and r.state not in('declined','cancelled')) then raise exception 'verify replacement delivery and buyer resolution';end if;
  -- Financial and physical remedy execution is deliberately not represented by a status change.
  if target='resolved' and (c.reason in ('payment','missing','damaged','wrong_item') or c.state='escalated') and not loxada_merch.refund_case_complete(c.id) then raise exception 'independent remedy review required';end if;
  insert into loxada_merch.case_message(id,case_id,actor_id,body) values(k,c.id,a.id,msg);
  update loxada_merch.customer_case set state=target,updated_at=clock_timestamp() where id=c.id;return c.id;
 else raise exception 'invalid action';end if;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_cases()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; j jsonb;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (
 select c.id,c.order_id,c.reason,c.description,c.state,c.created_at,c.updated_at,(select jsonb_build_object('id',r.id,'decision',r.decision,'explanation',r.explanation,'acknowledged_at',r.acknowledged_at) from loxada_merch.case_nonfinancial_resolution r where r.case_id=c.id and r.superseded_at is null) nonfinancial_resolution,case when a.role='administrator' then loxada_merch.nonfinancial_resolution_eligible(c.id) else false end nonfinancial_eligible,case when a.role='administrator' then loxada_merch.refund_case_complete(c.id) else false end can_resolve_refund,(select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) name,
 case when a.role='administrator' then ac.display_name end buyer,
 (select coalesce(jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name),'[]') from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=c.order_id) lines,
 (select o.state from loxada_merch.customer_order o where o.id=c.order_id) order_state,
 loxada_merch.replacement_case_ready(c.id) replacement_case_ready,coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'return_id',r.return_id,'quantity',r.quantity,'state',r.state,'name',s.name,'policy_evidence',r.policy_evidence,'received_quantity',coalesce((select max(received_quantity) from loxada_merch.replacement_receipt ro where ro.replacement_id=r.id),0)) order by r.proposed_at) from loxada_merch.replacement r join loxada_merch.sku s on s.id=r.sku_id where r.case_id=c.id),'[]') replacements,
 coalesce((select jsonb_agg((to_jsonb(rt)-'buyer_id'-'decision_by'-'received_by'-'inspected_by')||jsonb_build_object('disposition',(select to_jsonb(rd)-'recorded_by' from loxada_merch.return_disposition rd where rd.return_id=rt.id)) order by rt.requested_at) from loxada_merch.customer_return rt where rt.case_id=c.id),'[]') returns,
 coalesce((select jsonb_agg(jsonb_build_object('id',pr.id,'order_line_id',pr.order_line_id,'return_id',pr.return_id,'amount_minor',pr.amount_minor,'state',case when exists(select 1 from loxada_merch.refund_confirmation c where c.operation_id=(select id from loxada_merch.refund_operation where proposal_id=pr.id)) then 'classroom_refund_confirmed' when exists(select 1 from loxada_merch.refund_operation where proposal_id=pr.id) then 'refund_requested' when exists(select 1 from loxada_merch.refund_authority where proposal_id=pr.id and terminal is null) then 'authority_received' when exists(select 1 from loxada_merch.refund_assessment where proposal_id=pr.id and decision='recommend') and pr.state<>'withdrawn' then 'awaiting_hq' else pr.state end,'evidence',case when a.role='administrator' then pr.evidence end) order by pr.proposed_at) from loxada_merch.refund_proposal pr where pr.case_id=c.id),'[]') refund_proposals,
 coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'body',m.body,'sender',ma.role,'created_at',m.created_at) order by m.created_at) from loxada_merch.case_message m join loxada_merch.account ma on ma.id=m.actor_id where m.case_id=c.id),'[]') messages
 from loxada_merch.customer_case c join loxada_merch.account ac on ac.id=c.buyer_id

 where a.role='administrator' or c.buyer_id=a.id order by c.updated_at desc limit 100) x;
 return j;
end $function$;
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
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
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
 union all select 5,'cases','Prepare or deliver accepted replacements',count(*) from loxada_merch.replacement where state in('accepted','allocated','picked','packed','dispatched')
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'settlement','Settle invoiced supplier payables',count(*) from loxada_merch.supplier_payable p join loxada_merch.supplier_invoice i on i.payable_id=p.id where p.due_on<=(clock_timestamp() at time zone 'Asia/Manila')::date and not exists(select 1 from loxada_merch.supplier_settlement s where s.payable_id=p.id)
 union all select 8,'finance','Confirm requested classroom refunds',count(*) from loxada_merch.refund_operation where state='requested' and exists(select 1 from loxada_merch.checkout_config where singleton and classroom_enabled)
 union all select 9,'finance','Assess exceptional refund requests',count(*) from loxada_merch.refund_proposal pr where pr.state='awaiting_independent_review' and pr.proposed_by<>a.id and not exists(select 1 from loxada_merch.refund_assessment r where r.proposal_id=pr.id) and exists(select 1 from loxada_merch.finance_review_delegation d where d.staff_id=a.id and d.valid_until>clock_timestamp() and not exists(select 1 from loxada_merch.finance_review_revocation v where v.delegation_id=d.id))
 ) w where quantity>0;
 return result;
end$function$;;
