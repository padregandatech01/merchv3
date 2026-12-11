alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed','customer.refund.confirmed','sale.cost.recorded'));
CREATE OR REPLACE FUNCTION loxada_merch.confirm_delivery(p_actor uuid, p_order uuid, p_evidence text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;s shipment;r record;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into strict s from shipment where order_id=p_order for update;
 if o.state='delivered' then if s.delivery_evidence is distinct from p_evidence then raise exception 'delivery conflict';end if;return s.id;end if;
 if o.state<>'dispatched' or coalesce(length(trim(p_evidence)),0)=0 then raise exception 'invalid delivery';end if;
 update shipment set delivery_evidence=p_evidence,delivered_by=p_actor,delivered_at=now() where id=s.id;
 update customer_order set state='delivered' where id=p_order;
 for r in select sl.id,sl.quantity,l.id line_id,l.net_minor,sm.id movement_id,ce.value_delta_minor cost_delta from shipment_line sl join order_line l on l.id=sl.order_line_id left join stock_movement sm on sm.shipment_id=s.id and sm.sku_id=l.sku_id left join inventory_cost_entry ce on ce.movement_id=sm.id where sl.shipment_id=s.id loop
  if r.movement_id is null or r.cost_delta is null or r.cost_delta>0 then raise exception 'missing original acquisition cost';end if;
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.line.fulfilled','fulfillment_line',r.id,'fulfill:'||r.id,jsonb_build_object('order_line_id',r.line_id::text,'shipment_line_id',r.id::text,'quantity',r.quantity::text,'unit','each','net_minor',r.net_minor::text,'currency','PHP'));
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('sale.cost.recorded','sale_cost',r.movement_id,'sale-cost:'||r.movement_id,jsonb_build_object('currency','PHP','cost_kind','delivery','cost_minor',(-r.cost_delta)::text,'fulfillment_line_id',r.id::text,'stock_movement_id',r.movement_id::text,'quantity',r.quantity::text,'unit','each'));
 end loop;
 return s.id;
end$function$;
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
 elsif new.shipment_id is not null then
 if pool.quantity< -new.delta then raise exception 'insufficient costed stock';end if;
 delta_value:=-floor(pool.value_minor::numeric*(-new.delta)/pool.quantity)::bigint;
 elsif new.return_id is not null then
 select rt.order_line_id,l.quantity,-ce.value_delta_minor,sl.id into strict line_id,original_qty,original_cost,fulfillment_id from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id join loxada_merch.shipment_line sl on sl.order_line_id=l.id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id where rt.id=new.return_id and l.sku_id=new.sku_id;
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
end$function$;;
