-- P08 / FR-PH03 / I17 / CMD26: verified recovery of earlier count loss, not arbitrary opening stock.
alter table loxada_merch.inventory_count add column recovered_loss_movement_id uuid references loxada_merch.stock_movement(id);
alter table loxada_merch.inventory_count drop constraint inventory_count_state_check,drop constraint inventory_count_check,
 add check(state in('matched','discrepancy','superseded','loss_reconciled','recovery_reconciled')),
 add check((state in('superseded','loss_reconciled','recovery_reconciled'))=(resolved_at is not null and resolved_by is not null and resolution_evidence is not null)),
 add check((state='recovery_reconciled')=(recovered_loss_movement_id is not null)),add check(state<>'recovery_reconciled' or observed_on_hand>expected_on_hand);
create index inventory_count_recovered_loss on loxada_merch.inventory_count(recovered_loss_movement_id) where recovered_loss_movement_id is not null;
alter table loxada_merch.stock_movement drop constraint stock_movement_check,add constraint stock_movement_check check(num_nonnulls(receipt_id,shipment_id,return_id,count_id,replacement_id,recovery_id,quarantine_restock_id)=1 and (((receipt_id is not null or return_id is not null or recovery_id is not null or quarantine_restock_id is not null) and delta>0) or ((shipment_id is not null or replacement_id is not null) and delta<0) or count_id is not null));
create function loxada_merch.count_recovery_options(p_sku uuid,p_qty bigint) returns jsonb language sql stable set search_path=pg_catalog as $$
select coalesce(jsonb_agg(to_jsonb(x) order by x.recorded_at desc,x.loss_id),'[]'::jsonb) from (
 select m.id loss_id,c.counted_at,m.recorded_at,-m.delta-coalesce((select sum(sm.delta) from loxada_merch.stock_movement sm join loxada_merch.inventory_count r on r.id=sm.count_id where r.recovered_loss_movement_id=m.id),0) remaining_quantity,c.count_evidence,c.resolution_evidence from loxada_merch.stock_movement m join loxada_merch.inventory_count c on c.id=m.count_id and c.state='loss_reconciled' join loxada_merch.inventory_cost_entry ce on ce.movement_id=m.id and ce.quantity_delta=m.delta and ce.value_delta_minor<=0 where m.sku_id=p_sku and m.delta<0 and -m.delta-coalesce((select sum(sm.delta) from loxada_merch.stock_movement sm join loxada_merch.inventory_count r on r.id=sm.count_id where r.recovered_loss_movement_id=m.id),0)>=p_qty and p_qty>0 order by m.recorded_at desc,m.id limit 100
)x
$$;
create function loxada_merch.reconcile_count_recovery(p_actor uuid,p_data jsonb) returns uuid language plpgsql set search_path=pg_catalog as $$
declare c loxada_merch.inventory_count;s loxada_merch.stock;loss loxada_merch.stock_movement;k uuid;sku_key uuid;origin uuid;ev text;qty bigint;prior_qty numeric;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid count recovery';end if;
 k:=(p_data->>'id')::uuid;origin:=(p_data->>'line')::uuid;ev:=btrim(p_data->>'evidence');
 if k is null or origin is null or coalesce(length(ev),0) not between 1 and 500 then raise exception 'specific prior loss and recovery evidence required';end if;
 select sku_id into strict sku_key from loxada_merch.inventory_count where id=k;
 perform 1 from loxada_merch.sku where id=sku_key for update;
 select * into strict s from loxada_merch.stock where sku_id=sku_key for update;
 select * into strict c from loxada_merch.inventory_count where id=k for update;
 if c.state='recovery_reconciled' then
  if (c.recovered_loss_movement_id,c.resolved_by,c.resolution_evidence) is distinct from (origin,p_actor,ev) or not exists(select 1 from loxada_merch.stock_movement where count_id=c.id and delta=c.observed_on_hand-c.expected_on_hand) then raise exception 'reconciliation replay conflict';end if;return k;
 end if;
 if c.state<>'discrepancy' or c.stock_revision<>s.revision or c.expected_on_hand<>s.on_hand then raise exception 'count no longer current; recount';end if;
 qty:=c.observed_on_hand-s.on_hand;if qty<=0 then raise exception 'positive count discrepancy required';end if;
 select m.* into loss from loxada_merch.stock_movement m join loxada_merch.inventory_count x on x.id=m.count_id and x.state='loss_reconciled' join loxada_merch.inventory_cost_entry ce on ce.movement_id=m.id and ce.quantity_delta=m.delta and ce.value_delta_minor<=0 where m.id=origin and m.sku_id=sku_key and m.delta<0 and m.recorded_at<=c.counted_at for update of m;
 if not found then raise exception 'verified original count loss required';end if;
 select coalesce(sum(sm.delta),0) into prior_qty from loxada_merch.stock_movement sm join loxada_merch.inventory_count r on r.id=sm.count_id where r.recovered_loss_movement_id=origin;
 if prior_qty+qty> -loss.delta::numeric then raise exception 'recovery exceeds original count loss';end if;
 update loxada_merch.inventory_count set state='recovery_reconciled',recovered_loss_movement_id=origin,resolved_by=p_actor,resolved_at=clock_timestamp(),resolution_evidence=ev where id=k;
 update loxada_merch.stock set on_hand=on_hand+qty where sku_id=sku_key;
 insert into loxada_merch.stock_movement(sku_id,count_id,delta) values(sku_key,k,qty);
 return k;
end $$;
revoke all on function loxada_merch.count_recovery_options(uuid,bigint),loxada_merch.reconcile_count_recovery(uuid,jsonb) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.merch_inventory_count(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;s loxada_merch.stock;c loxada_merch.inventory_count;k uuid;sku_key uuid;qty bigint;v bigint;ev text;delta bigint;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 or p_action not in('record_count','reconcile_count_loss','reconcile_count_recovery') then raise exception 'invalid count action';end if;
 ev:=trim(p_data->>'evidence');if coalesce(length(ev),0) not between 1 and 500 then raise exception 'actual count evidence required';end if;
 if p_action='reconcile_count_recovery' then return loxada_merch.reconcile_count_recovery(a.id,p_data);end if;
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
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.record_inventory_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare pool loxada_merch.inventory_cost_pool; current_qty bigint;delta_value bigint;line_id uuid;original_qty bigint;original_cost bigint;previous_qty bigint;fulfillment_id uuid;origin_return uuid;origin_recovery uuid;z loxada_merch.quarantine_release;
begin
 select on_hand into strict current_qty from loxada_merch.stock where sku_id=new.sku_id for update;
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(new.sku_id,0,0) on conflict do nothing;
 select * into strict pool from loxada_merch.inventory_cost_pool where sku_id=new.sku_id for update;
 if pool.quantity<>current_qty-new.delta then raise exception 'inventory cost quantity mismatch; reconcile opening balance';end if;
 origin_return:=new.return_id;origin_recovery:=new.recovery_id;
 if new.quarantine_restock_id is not null then
  select * into strict z from loxada_merch.quarantine_release where id=new.quarantine_restock_id and disposition='restocked_after_reinspection' and quantity=new.delta;
  origin_return:=z.customer_return_id;origin_recovery:=z.recovered_stock_id;
 end if;
 if new.receipt_id is not null then
 select r.acquisition_minor into strict delta_value from loxada_merch.receipt r join loxada_merch.supplier_commitment c on c.id=r.commitment_id where r.id=new.receipt_id and c.sku_id=new.sku_id and r.quantity=new.delta;
 elsif new.count_id is not null and new.delta>0 then
 select -loss.delta,-ce.value_delta_minor into strict original_qty,original_cost from loxada_merch.inventory_count c join loxada_merch.stock_movement loss on loss.id=c.recovered_loss_movement_id and loss.sku_id=new.sku_id and loss.delta<0 and loss.count_id is not null join loxada_merch.inventory_cost_entry ce on ce.movement_id=loss.id where c.id=new.count_id and c.sku_id=new.sku_id and c.observed_on_hand-c.expected_on_hand=new.delta and c.state='recovery_reconciled';
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.inventory_count c on c.id=sm.count_id where c.recovered_loss_movement_id=(select recovered_loss_movement_id from loxada_merch.inventory_count where id=new.count_id) and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'recovery exceeds original count loss';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 elsif new.shipment_id is not null or new.count_id is not null or new.replacement_id is not null then
 if pool.quantity< -new.delta then raise exception 'insufficient costed stock';end if;
 delta_value:=-floor(pool.value_minor::numeric*(-new.delta)/pool.quantity)::bigint;
 elsif origin_recovery is not null then
 select dl.shipment_line_id,dl.missing_quantity,dl.missing_cost_minor into strict fulfillment_id,original_qty,original_cost from loxada_merch.recovered_stock rs join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=rs.shipment_line_id where rs.id=origin_recovery and (new.quarantine_restock_id is not null or rs.sellable_quantity=new.delta) and exists(select 1 from loxada_merch.shipment_line sl join loxada_merch.order_line l on l.id=sl.order_line_id where sl.id=rs.shipment_line_id and l.sku_id=new.sku_id);
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm left join loxada_merch.quarantine_release z2 on z2.id=sm.quarantine_restock_id join loxada_merch.recovered_stock rs on rs.id=coalesce(sm.recovery_id,z2.recovered_stock_id) where rs.shipment_line_id=fulfillment_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'recovery exceeds missing cost scope';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 elsif origin_return is not null then
 select rt.order_line_id,loxada_merch.recognized_quantity(l.id),coalesce(dl.received_cost_minor,-ce.value_delta_minor),sl.id into strict line_id,original_qty,original_cost,fulfillment_id from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id join loxada_merch.shipment_line sl on sl.order_line_id=l.id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id left join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=sl.id where rt.id=origin_return and l.sku_id=new.sku_id;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm left join loxada_merch.quarantine_release z2 on z2.id=sm.quarantine_restock_id join loxada_merch.customer_return rt on rt.id=coalesce(sm.return_id,z2.customer_return_id) where rt.order_line_id=line_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'return cost exceeds original dispatch';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 else raise exception 'unrecognized stock movement';end if;
 update loxada_merch.inventory_cost_pool set quantity=current_qty,value_minor=pool.value_minor+delta_value where sku_id=new.sku_id;
 insert into loxada_merch.inventory_cost_entry(movement_id,sku_id,quantity_delta,value_delta_minor) values(new.id,new.sku_id,new.delta,delta_value);
 if origin_return is not null then
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',new.id,'sale-cost:'||new.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',delta_value::text,'fulfillment_line_id',fulfillment_id::text,'stock_movement_id',new.id::text,'quantity',new.delta::text,'unit','each'));
 end if;
 return new;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.capture_stock_movement()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare z loxada_merch.quarantine_release;
begin
 if new.quarantine_restock_id is not null then select * into strict z from loxada_merch.quarantine_release where id=new.quarantine_restock_id and disposition='restocked_after_reinspection';end if;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',new.id,'stock:'||new.id,jsonb_build_object('currency','PHP','movement_kind',case when new.receipt_id is not null then 'receipt' when new.return_id is not null or z.customer_return_id is not null then 'return' when new.count_id is not null and new.delta>0 then 'count_recovery' when new.count_id is not null then 'count_loss' when new.replacement_id is not null then 'replacement_dispatch' when new.recovery_id is not null or z.recovered_stock_id is not null then 'recovery' else 'dispatch' end,'quantity',new.delta::text,'sku_id',new.sku_id::text,'source_record_key',coalesce(new.receipt_id,new.shipment_id,new.return_id,new.count_id,new.replacement_id,new.recovery_id,new.quarantine_restock_id)::text,'unit','each')||case when new.count_id is not null and new.delta>0 then jsonb_build_object('loss_movement_id',(select recovered_loss_movement_id::text from loxada_merch.inventory_count where id=new.count_id)) else '{}'::jsonb end);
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
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null or z.customer_return_id is not null then 'return' when m.count_id is not null and m.delta>0 then 'count_recovery' when m.count_id is not null then 'count_loss' when m.replacement_id is not null then 'replacement_dispatch' when m.recovery_id is not null or z.recovered_stock_id is not null then 'recovery' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id,m.count_id,m.replacement_id,m.recovery_id,m.quarantine_restock_id)::text,'unit','each')||case when m.count_id is not null and m.delta>0 then jsonb_build_object('loss_movement_id',(select recovered_loss_movement_id::text from loxada_merch.inventory_count where id=m.count_id)) else '{}'::jsonb end from loxada_merch.stock_movement m left join loxada_merch.quarantine_release z on z.id=m.quarantine_restock_id
 union all select 'supplier.payable.recognized','supplier_payable',p.id,'payable:'||p.id,loxada_merch.payable_source_payload(p) from loxada_merch.supplier_payable p
 union all select 'supplier.settlement.confirmed','supplier_settlement',s.id,'settlement:'||s.id,jsonb_build_object('amount_minor',s.amount_minor::text,'currency',s.currency,'payable_key',p.id::text,'provider_effect_key',s.provider_effect_key,'supplier_key',p.supplier_id::text) from loxada_merch.supplier_settlement s join loxada_merch.supplier_payable p on p.id=s.payable_id
 union all select case when pr.order_line_id is null then 'shipping.refund.confirmed' else 'customer.refund.confirmed' end,'refund_operation',op.id,'refund:'||op.id,(jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'provider_effect_key',op.provider_effect_key)||case when pr.order_line_id is null then jsonb_build_object('order_id',b.order_id::text,'obligation_id',b.id::text) else jsonb_build_object('order_line_key',pr.order_line_id::text) end) from loxada_merch.refund_confirmation c join loxada_merch.refund_operation op on op.id=c.operation_id join loxada_merch.refund_proposal pr on pr.id=op.proposal_id join loxada_merch.obligation b on b.id=op.obligation_id
 union all select 'supplier.advance.confirmed','supplier_advance',a.id,'supplier-advance:'||a.id,jsonb_build_object('amount_minor',a.amount_minor::text,'commitment_key',a.commitment_id::text,'currency','PHP','provider_effect_key',a.provider_effect_key,'supplier_key',a.supplier_id::text) from loxada_merch.supplier_advance a where a.confirmed_at is not null
 union all select 'supplier.advance.recovered','supplier_advance_recovery',r.id,'supplier-recovery:'||r.id,loxada_merch.advance_recovery_payload(r) from loxada_merch.supplier_advance_recovery r where r.confirmed_at is not null
 union all select 'supplier.balance.closed','supplier_balance',b.id,'supplier-balance:'||b.id,loxada_merch.supplier_balance_payload(b) from loxada_merch.supplier_balance b join loxada_merch.supplier_payable p on p.id=b.payable_id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-ce.value_delta_minor)::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sl.quantity::text,'unit','each') from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id and sh.delivered_at is not null join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.stock_movement sm on sm.shipment_id=sh.id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id
 union all select 'sale.cost.recorded','sale_cost',sm.id,'sale-cost:'||sm.id,jsonb_build_object('currency','PHP','cost_kind','return','cost_minor',ce.value_delta_minor::text,'fulfillment_line_id',sl.id::text,'stock_movement_id',sm.id::text,'quantity',sm.delta::text,'unit','each') from loxada_merch.stock_movement sm join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id left join loxada_merch.quarantine_release z on z.id=sm.quarantine_restock_id join loxada_merch.customer_return rt on rt.id=coalesce(sm.return_id,z.customer_return_id) join loxada_merch.shipment_line sl on sl.order_line_id=rt.order_line_id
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
 (select count(*) from loxada_merch.receipt r where (r.acquisition_minor>0 and not exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id and p.amount_minor=r.acquisition_minor)) or (r.acquisition_minor=0 and exists(select 1 from loxada_merch.supplier_payable p where p.receipt_id=r.id))) missing_payable,
 (select count(*) from loxada_merch.shipment_line sl join loxada_merch.shipment sh on sh.id=sl.shipment_id join loxada_merch.order_line l on l.id=sl.order_line_id where not exists(select 1 from loxada_merch.stock_movement sm where sm.shipment_id=sh.id and sm.sku_id=l.sku_id and sm.delta=-sl.quantity)) missing_dispatch_movement,
 (select count(*) from loxada_merch.refund_operation op join loxada_merch.refund_proposal p on p.id=op.proposal_id join loxada_merch.refund_confirmation cf on cf.operation_id=op.id join loxada_merch.shipment_line sl on sl.order_line_id=p.order_line_id where op.state='confirmed' and coalesce(loxada_merch.recognized_quantity(p.order_line_id),0)>0 and not exists(select 1 from loxada_merch.shortfall_refund_proposal sr where sr.proposal_id=p.id) and not exists(select 1 from loxada_merch.sale_adjustment sa where sa.refund_operation_id=op.id)) missing_sale_classification
 )
 select jsonb_build_object('complete',not exists(select 1 from stats where missing_count+orphan_count+mismatch_count>0) and missing_cost+missing_payable+missing_dispatch_movement+missing_sale_classification=0,'families',coalesce((select jsonb_agg(to_jsonb(s) order by family) from stats s),'[]'),'missing_cost',missing_cost,'missing_payable',missing_payable,'missing_dispatch_movement',missing_dispatch_movement,'missing_sale_classification',missing_sale_classification) from structural
$function$;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,loxada_merch.product_media_ready(s.id) media_ready,o.id offer_id,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,st.revision stock_revision,(select jsonb_build_object('id',ic.id,'state',ic.state,'expected_on_hand',ic.expected_on_hand,'observed_on_hand',ic.observed_on_hand,'counted_at',ic.counted_at,'stock_revision',ic.stock_revision,'recovered_loss_movement_id',ic.recovered_loss_movement_id,'recovery_options',case when ic.state='discrepancy' and ic.observed_on_hand>ic.expected_on_hand then loxada_merch.count_recovery_options(s.id,ic.observed_on_hand-ic.expected_on_hand) else '[]'::jsonb end) from loxada_merch.inventory_count ic where ic.sku_id=s.id order by ic.counted_at desc,ic.id desc limit 1) inventory_count,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select id,unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id,(select jsonb_build_object('quote_id',v.quote_id,'state',v.quote_state,'revision_event_id',v.event_id,'event_action',v.event_action,'event_evidence',v.event_evidence,'revisable',v.revisable,'quantity',sq.quantity,'unit_cost_minor',sq.unit_cost_minor,'fixed_fee_minor',sq.fixed_fee_minor,'advance_minor',sq.advance_minor,'recover_unused_advance',sq.recover_unused_advance,'credit_limit_minor',sq.credit_limit_minor,'credit_terms',sq.credit_terms,'lead_days',sq.lead_days,'pack_size',sq.pack_size,'payment_due_days',sq.payment_due_days,'terms',sq.terms,'rights_terms',sq.rights_terms,'valid_until',sq.valid_until) from loxada_merch.quote_version_status v join loxada_merch.supplier_quote sq on sq.id=v.quote_id where v.request_id=r.id and not v.superseded) current_quote from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.fixed_fee_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.advance_minor,q.recover_unused_advance,q.credit_limit_minor,q.credit_terms,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state,v.quote_state,v.reviewable,v.withdrawable,v.event_id,v.event_action,v.event_evidence,v.superseded,q.revision_of,q.revision_event_id from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.quote_version_status v on v.quote_id=q.id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,c.fixed_fee_minor,loxada_merch.supply_uncommitted_quantity(c.id) shipment_capacity,loxada_merch.contract_advance(c.id) advance_minor,loxada_merch.advance_remaining(c.id) advance_remaining_minor,loxada_merch.supplier_completion_with_record(c.id) completion,loxada_merch.advance_recovery_workspace(c.id) advance_recovery,(select jsonb_build_object('id',sa.id,'invoice_ref',sa.invoice_ref,'confirmed_at',sa.confirmed_at,'amount_minor',sa.amount_minor) from loxada_merch.supplier_advance sa where sa.commitment_id=c.id) advance_record,case when a.role='administrator' then (select supplier_sandbox_enabled from loxada_merch.checkout_config where singleton) else false end sandbox_enabled,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason,'quarantined_quantity',d.quarantined_quantity,'returned_to_supplier_quantity',d.returned_to_supplier_quantity,'inspected_by',d.inspected_by,'reinspected_accepted',coalesce((select sum(z.quantity) from loxada_merch.quarantine_release z where z.supply_delivery_id=d.id and z.disposition='accepted_after_reinspection'),0)) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,loxada_merch.credit_workspace(p.id) credit,coalesce(bl.credit_minor,0) applied_credit_minor,coalesce(ss.confirmed_at,bl.confirmed_at) confirmed_at,coalesce(bl.advance_minor,0) applied_advance_minor,case when bl.id is not null then bl.cash_minor when ss.id is not null then ss.amount_minor else null end confirmed_cash_minor,case when bl.id is null and ss.id is null then least(p.amount_minor-coalesce((select n.amount_minor from loxada_merch.supplier_credit_note n where n.payable_id=p.id and n.cancelled_at is null),0),loxada_merch.advance_remaining(p.commitment_id)) else null end available_advance_minor,case when ss.id is not null or bl.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id left join loxada_merch.supplier_balance bl on bl.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when a.role='administrator' then loxada_merch.preparation_complete(o.id) else false end preparation_complete,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,case when o.state='dispatched' then loxada_merch.has_delivery_discrepancy(o.id) else false end delivery_discrepancy,(select jsonb_build_object('case_id',ds.case_id,'evidence',ds.evidence,'completed_at',ds.completed_at,'shipping_minor',o.shipping_minor,'shipping_review',(select jsonb_build_object('amount_minor',ss.amount_minor,'evidence',ss.evidence,'confirmed',ss.amount_minor=0 or exists(select 1 from loxada_merch.refund_operation op join loxada_merch.refund_confirmation cf on cf.operation_id=op.id where op.proposal_id=ss.proposal_id and op.state='confirmed' and cf.amount_minor=ss.amount_minor)) from loxada_merch.shortfall_shipping_review ss left join loxada_merch.refund_proposal pr on pr.id=ss.proposal_id where ss.order_id=o.id and (ss.proposal_id is null or pr.state<>'withdrawn') order by ss.recorded_at desc limit 1),'lines',(select jsonb_agg(to_jsonb(dl)||jsonb_build_object('name',s.name,'recovered_quantity',coalesce((select sum(received_quantity) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),0),'recovery_records',coalesce((select jsonb_agg(jsonb_build_object('received_quantity',rs.received_quantity,'sellable_quantity',rs.sellable_quantity,'quarantined_quantity',rs.quarantined_quantity,'disposed_quantity',rs.disposed_quantity,'recorded_at',rs.recorded_at) order by rs.recorded_at) from loxada_merch.recovered_stock rs where rs.shipment_line_id=dl.shipment_line_id),'[]'),'refund_pending',exists(select 1 from loxada_merch.shortfall_refund_proposal sr join loxada_merch.refund_proposal pr on pr.id=sr.proposal_id and pr.state<>'withdrawn' where sr.shipment_line_id=dl.shipment_line_id)) order by s.name) from loxada_merch.delivery_shortfall_line dl join loxada_merch.shipment_line sl on sl.id=dl.shipment_line_id join loxada_merch.order_line l on l.id=sl.order_line_id join loxada_merch.sku s on s.id=l.sku_id where dl.order_id=o.id)) from loxada_merch.delivery_shortfall ds where ds.order_id=o.id) shortfall,case when a.role='administrator' then loxada_merch.routine_cancel_eligible(o.id) else false end routine_cancel_eligible,loxada_merch.customer_terms_view(o.customer_terms_id) customer_terms,case when a.role='administrator' then loxada_merch.contractual_cancel_due(o.id) else false end contractual_cancel_due,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot,(select to_jsonb(pc)-'requested_by'-'decision_by' from loxada_merch.paid_cancellation pc where pc.order_id=o.id) cancellation,(select jsonb_agg(jsonb_build_object('id',b.id,'name',coalesce(s.name,'Shipping'),'amount_minor',b.amount_minor,'remaining_minor',b.amount_minor-coalesce((select sum(amount_minor) from loxada_merch.refund_proposal p where p.obligation_id=b.id and p.state<>'withdrawn'),0)) order by b.kind,b.id) from loxada_merch.obligation b left join loxada_merch.order_line l on l.id=b.order_line_id left join loxada_merch.sku s on s.id=l.sku_id where b.order_id=o.id) refund_components, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor,'preparation',case when a.role='administrator' then (select jsonb_build_object('picked_at',f.picked_at,'packed_at',f.packed_at) from loxada_merch.fulfillment_preparation f where f.order_line_id=l.id) end,'observations',coalesce((select jsonb_agg(jsonb_build_object('quantity',d.received_quantity,'evidence',d.evidence,'recorded_at',d.recorded_at) order by d.recorded_at desc,d.id desc) from loxada_merch.shipment_line sl join lateral(select * from loxada_merch.delivery_observation where shipment_line_id=sl.id order by recorded_at desc,id desc limit 20)d on true where sl.order_line_id=l.id),'[]')) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;