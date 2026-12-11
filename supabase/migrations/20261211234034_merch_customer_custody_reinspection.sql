-- P08/P09, FR-PH03/05, I17/I18: inspected eligible customer custody returns at original dispatch cost, not current cost.
alter table loxada_merch.quarantine_release drop constraint quarantine_release_disposition_check,add constraint quarantine_release_disposition_check check(disposition in('disposed','returned_to_supplier','accepted_after_reinspection','restocked_after_reinspection')),add constraint quarantine_restock_source check(disposition<>'restocked_after_reinspection' or (supply_delivery_id is null and num_nonnulls(customer_return_id,recovered_stock_id)=1));
alter table loxada_merch.stock_movement add column quarantine_restock_id uuid unique references loxada_merch.quarantine_release(id);
alter table loxada_merch.stock_movement drop constraint stock_movement_check,add constraint stock_movement_check check(num_nonnulls(receipt_id,shipment_id,return_id,count_id,replacement_id,recovery_id,quarantine_restock_id)=1 and (((receipt_id is not null or return_id is not null or recovery_id is not null or quarantine_restock_id is not null) and delta>0) or ((shipment_id is not null or count_id is not null or replacement_id is not null) and delta<0)));
create function loxada_merch.customer_custody_restock_limit(p_kind text,p_id uuid) returns bigint language sql stable set search_path=pg_catalog as $$
select coalesce((select greatest(0,least(q.remaining_quantity,case when p_kind='return' then rt.eligible_quantity-d.sellable_quantity-coalesce((select sum(z.quantity) from loxada_merch.quarantine_release z where z.customer_return_id=rt.id and z.disposition='restocked_after_reinspection'),0) when p_kind='recovery' and ds.completed_at is not null then q.remaining_quantity else 0 end))::bigint from loxada_merch.quarantine_custody q left join loxada_merch.customer_return rt on p_kind='return' and rt.id=p_id and rt.state='inspected' left join loxada_merch.return_disposition d on d.return_id=rt.id left join loxada_merch.recovered_stock rs on p_kind='recovery' and rs.id=p_id left join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=rs.shipment_line_id left join loxada_merch.delivery_shortfall ds on ds.order_id=dl.order_id where q.source_kind=p_kind and q.source_id=p_id and ((p_kind='return' and rt.id is not null and d.return_id is not null) or (p_kind='recovery' and ds.completed_at is not null))),0)
$$;
create function loxada_merch.restock_customer_custody(p_actor uuid,p_data jsonb) returns uuid language plpgsql set search_path=pg_catalog as $$
declare kind text;src uuid;k uuid;qty bigint;ev text;sku_key uuid;line_key uuid;o uuid;shipment_key uuid;z loxada_merch.quarantine_release;limit_qty bigint;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 or p_data->>'disposition' is distinct from 'restocked_after_reinspection' then raise exception 'invalid custody reinspection';end if;
 kind:=p_data->>'reason';src:=(p_data->>'id')::uuid;k:=(p_data->>'key')::uuid;qty:=(p_data->>'quantity')::bigint;ev:=btrim(p_data->>'evidence');
 if kind is null or kind not in('return','recovery') or src is null or k is null or qty is null or qty<=0 or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact customer custody and reinspection evidence required';end if;
 if kind='return' then
  perform 1 from loxada_merch.customer_return where id=src and state='inspected' for update;
  if not found then raise exception 'inspected return required';end if;
  perform 1 from loxada_merch.return_disposition where return_id=src for update;
  select l.id,l.sku_id into strict line_key,sku_key from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id where rt.id=src for update of l;
 else
  select dl.order_id,rs.shipment_line_id into strict o,shipment_key from loxada_merch.recovered_stock rs join loxada_merch.delivery_shortfall_line dl on dl.shipment_line_id=rs.shipment_line_id where rs.id=src;
  perform 1 from loxada_merch.customer_order where id=o for update;
  perform 1 from loxada_merch.delivery_shortfall_line where shipment_line_id=shipment_key for update;
  perform 1 from loxada_merch.recovered_stock where id=src for update;
  select l.sku_id into strict sku_key from loxada_merch.shipment_line sl join loxada_merch.order_line l on l.id=sl.order_line_id where sl.id=shipment_key;
  perform 1 from loxada_merch.sku where id=sku_key for update;
 end if;
 select * into z from loxada_merch.quarantine_release where id=k;
 if found then
  if (z.customer_return_id,z.recovered_stock_id,z.quantity,z.disposition,z.evidence,z.recorded_by) is distinct from (case when kind='return' then src end,case when kind='recovery' then src end,qty,'restocked_after_reinspection'::text,ev,p_actor) or not exists(select 1 from loxada_merch.stock_movement where quarantine_restock_id=k and sku_id=sku_key and delta=qty) then raise exception 'release replay conflict';end if;return k;
 end if;
 limit_qty:=loxada_merch.customer_custody_restock_limit(kind,src);
 if qty>limit_qty then raise exception 'quantity exceeds verified eligible customer custody';end if;
 insert into loxada_merch.quarantine_release(id,customer_return_id,recovered_stock_id,quantity,disposition,evidence,recorded_by) values(k,case when kind='return' then src end,case when kind='recovery' then src end,qty,'restocked_after_reinspection',ev,p_actor);
 update loxada_merch.stock set on_hand=on_hand+qty where sku_id=sku_key;if not found then raise exception 'stock missing';end if;
 insert into loxada_merch.stock_movement(sku_id,quarantine_restock_id,delta) values(sku_key,k,qty);return k;
end $$;
revoke all on function loxada_merch.customer_custody_restock_limit(text,uuid),loxada_merch.restock_customer_custody(uuid,jsonb) from public,anon,authenticated,service_role;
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
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',new.id,'stock:'||new.id,jsonb_build_object('currency','PHP','movement_kind',case when new.receipt_id is not null then 'receipt' when new.return_id is not null or z.customer_return_id is not null then 'return' when new.count_id is not null then 'count_loss' when new.replacement_id is not null then 'replacement_dispatch' when new.recovery_id is not null or z.recovered_stock_id is not null then 'recovery' else 'dispatch' end,'quantity',new.delta::text,'sku_id',new.sku_id::text,'source_record_key',coalesce(new.receipt_id,new.shipment_id,new.return_id,new.count_id,new.replacement_id,new.recovery_id,new.quarantine_restock_id)::text,'unit','each'));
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
 union all select 'stock.movement.recorded','stock_movement',m.id,'stock:'||m.id,jsonb_build_object('currency','PHP','movement_kind',case when m.receipt_id is not null then 'receipt' when m.return_id is not null or z.customer_return_id is not null then 'return' when m.count_id is not null then 'count_loss' when m.replacement_id is not null then 'replacement_dispatch' when m.recovery_id is not null or z.recovered_stock_id is not null then 'recovery' else 'dispatch' end,'quantity',m.delta::text,'sku_id',m.sku_id::text,'source_record_key',coalesce(m.receipt_id,m.shipment_id,m.return_id,m.count_id,m.replacement_id,m.recovery_id,m.quarantine_restock_id)::text,'unit','each') from loxada_merch.stock_movement m left join loxada_merch.quarantine_release z on z.id=m.quarantine_restock_id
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
CREATE OR REPLACE FUNCTION public.merch_quarantine_command(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; src uuid;k uuid;kind text;qty bigint;disp text;ev text;lot record;replay loxada_merch.quarantine_release;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid quarantine request';end if;
 src:=(p_data->>'id')::uuid;k:=(p_data->>'key')::uuid;kind:=p_data->>'reason';qty:=(p_data->>'quantity')::bigint;disp:=p_data->>'disposition';ev:=btrim(p_data->>'evidence');
 if disp='restocked_after_reinspection' then return loxada_merch.restock_customer_custody(a.id,p_data);end if;
 if disp='accepted_after_reinspection' then return loxada_merch.accept_quarantined_supply(a.id,p_data);end if;
 if src is null or k is null or qty is null or qty<=0 or kind is null or kind not in('supply','return','recovery') or disp is null or disp not in('disposed','returned_to_supplier') or (disp='returned_to_supplier' and kind<>'supply') or coalesce(length(ev),0) not between 1 and 500 then raise exception 'exact custody and removal evidence required';end if;
 if kind='supply' then perform 1 from loxada_merch.supply_delivery where id=src for update;
 elsif kind='return' then perform 1 from loxada_merch.return_disposition where return_id=src for update;
 else perform 1 from loxada_merch.recovered_stock where id=src for update;end if;
 select * into replay from loxada_merch.quarantine_release where id=k;
 if replay.id is not null then
 if (replay.supply_delivery_id,replay.customer_return_id,replay.recovered_stock_id,replay.quantity,replay.disposition,replay.evidence,replay.recorded_by) is distinct from (case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id) then raise exception 'release replay conflict';end if;return k;end if;
 select * into lot from loxada_merch.quarantine_custody where source_kind=kind and source_id=src;
 if not found or qty>lot.remaining_quantity then raise exception 'quantity exceeds current quarantined custody';end if;
 insert into loxada_merch.quarantine_release(id,supply_delivery_id,customer_return_id,recovered_stock_id,quantity,disposition,evidence,recorded_by)
 values(k,case when kind='supply' then src end,case when kind='return' then src end,case when kind='recovery' then src end,qty,disp,ev,a.id);
 return k;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_quarantine_workspace(p_closed boolean DEFAULT false, p_after text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_closed is null or p_after is null or length(p_after)>60 then raise exception 'invalid query';end if;
 with page as(
 select q.*,s.name,s.code,case when q.source_kind='supply' then greatest(0,least(q.remaining_quantity,loxada_merch.supply_uncommitted_quantity(d.commitment_id))) else loxada_merch.customer_custody_restock_limit(q.source_kind,q.source_id) end reinspection_limit,q.source_kind||':'||q.source_id::text cursor
 from loxada_merch.quarantine_custody q join loxada_merch.sku s on s.id=q.sku_id left join loxada_merch.supply_delivery d on q.source_kind='supply' and d.id=q.source_id
 where ((q.remaining_quantity=0)=p_closed) and (q.source_kind||':'||q.source_id::text)>p_after
 order by q.source_kind||':'||q.source_id::text limit 101
 ), visible as(select * from page order by cursor limit 100)
 select jsonb_build_object('rows',coalesce(jsonb_agg(to_jsonb(v)||jsonb_build_object('history',coalesce((select jsonb_agg(to_jsonb(h) order by h.recorded_at desc) from (select r.id,r.quantity,r.disposition,r.evidence,r.recorded_at,r.accepted_receipt_id from loxada_merch.quarantine_release r where (v.source_kind='supply' and r.supply_delivery_id=v.source_id) or (v.source_kind='return' and r.customer_return_id=v.source_id) or (v.source_kind='recovery' and r.recovered_stock_id=v.source_id) order by recorded_at desc,id desc limit 20)h),'[]'::jsonb)) order by cursor),'[]'::jsonb),'next',case when (select count(*) from page)>100 then max(cursor) else null end) into result from visible v;
 return result;
end $function$;