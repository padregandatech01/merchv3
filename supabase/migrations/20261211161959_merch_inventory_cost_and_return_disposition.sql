-- P08: moving weighted average management cost, integer minor units, cost preserved at dispatch.
do $$begin if exists(select 1 from loxada_merch.stock where on_hand<>0) then raise exception 'opening balance cost evidence required';end if;end$$;
create table loxada_merch.inventory_cost_pool(sku_id uuid primary key references loxada_merch.sku(id),quantity bigint not null check(quantity>=0),value_minor bigint not null check(value_minor>=0),check(quantity<>0 or value_minor=0));
create table loxada_merch.inventory_cost_entry(movement_id uuid primary key references loxada_merch.stock_movement(id),sku_id uuid not null references loxada_merch.sku(id),quantity_delta bigint not null check(quantity_delta<>0),value_delta_minor bigint not null,recorded_at timestamptz not null default clock_timestamp(),check((quantity_delta>0 and value_delta_minor>=0) or (quantity_delta<0 and value_delta_minor<=0)));
create table loxada_merch.return_disposition(return_id uuid primary key references loxada_merch.customer_return(id),sellable_quantity bigint not null check(sellable_quantity>=0),quarantined_quantity bigint not null check(quarantined_quantity>=0),disposed_quantity bigint not null check(disposed_quantity>=0),evidence text not null check(length(trim(evidence)) between 1 and 2000),recorded_by uuid not null references loxada_merch.account(id),recorded_at timestamptz not null default clock_timestamp());
alter table loxada_merch.stock_movement add column return_id uuid unique references loxada_merch.return_disposition(return_id);
alter table loxada_merch.stock_movement drop constraint stock_movement_check,add check((receipt_id is not null and shipment_id is null and return_id is null and delta>0) or (shipment_id is not null and receipt_id is null and return_id is null and delta<0) or (return_id is not null and receipt_id is null and shipment_id is null and delta>0));
alter table loxada_merch.inventory_cost_pool enable row level security;
alter table loxada_merch.inventory_cost_entry enable row level security;
alter table loxada_merch.return_disposition enable row level security;
revoke all on loxada_merch.inventory_cost_pool,loxada_merch.inventory_cost_entry,loxada_merch.return_disposition from public,anon,authenticated,service_role;
create function loxada_merch.record_inventory_cost() returns trigger language plpgsql set search_path=pg_catalog as $$
declare pool loxada_merch.inventory_cost_pool; current_qty bigint;delta_value bigint;line_id uuid;original_qty bigint;original_cost bigint;previous_qty bigint;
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
 select rt.order_line_id,l.quantity,-ce.value_delta_minor into strict line_id,original_qty,original_cost from loxada_merch.customer_return rt join loxada_merch.order_line l on l.id=rt.order_line_id join loxada_merch.shipment_line sl on sl.order_line_id=l.id join loxada_merch.stock_movement sm on sm.shipment_id=sl.shipment_id and sm.sku_id=l.sku_id join loxada_merch.inventory_cost_entry ce on ce.movement_id=sm.id where rt.id=new.return_id and l.sku_id=new.sku_id;
 select coalesce(sum(sm.delta),0) into previous_qty from loxada_merch.stock_movement sm join loxada_merch.customer_return rt on rt.id=sm.return_id where rt.order_line_id=line_id and sm.id<>new.id;
 if previous_qty+new.delta>original_qty then raise exception 'return cost exceeds original dispatch';end if;
 delta_value:=floor(original_cost::numeric*(previous_qty+new.delta)/original_qty)::bigint-floor(original_cost::numeric*previous_qty/original_qty)::bigint;
 else raise exception 'unrecognized stock movement';end if;
 update loxada_merch.inventory_cost_pool set quantity=current_qty,value_minor=pool.value_minor+delta_value where sku_id=new.sku_id;
 insert into loxada_merch.inventory_cost_entry(movement_id,sku_id,quantity_delta,value_delta_minor) values(new.id,new.sku_id,new.delta,delta_value);
 return new;
end$$;
revoke all on function loxada_merch.record_inventory_cost() from public,anon,authenticated,service_role;
create trigger cost_inventory_movement after insert on loxada_merch.stock_movement for each row execute function loxada_merch.record_inventory_cost();
create or replace function loxada_merch.capture_stock_movement() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',new.id,'stock:'||new.id,jsonb_build_object('currency','PHP','movement_kind',case when new.receipt_id is not null then 'receipt' when new.return_id is not null then 'return' else 'dispatch' end,'quantity',new.delta::text,'sku_id',new.sku_id::text,'source_record_key',coalesce(new.receipt_id,new.shipment_id,new.return_id)::text,'unit','each'));
 return new;
end$$;
create function public.merch_dispose_return(p_data jsonb) returns uuid language plpgsql security definer set search_path=pg_catalog as $$
declare a loxada_merch.account;r loxada_merch.customer_return;l loxada_merch.order_line;d loxada_merch.return_disposition;sell bigint;quarantine bigint;disposed bigint;ev text;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict r from loxada_merch.customer_return where id=(p_data->>'id')::uuid and state='inspected' for update;
 select * into strict l from loxada_merch.order_line where id=r.order_line_id for update;
 sell:=(p_data->>'sellable')::bigint;quarantine:=(p_data->>'quarantined')::bigint;disposed:=(p_data->>'disposed')::bigint;ev:=trim(p_data->>'evidence');
 if sell is null or quarantine is null or disposed is null or sell<0 or quarantine<0 or disposed<0 or sell>r.eligible_quantity or sell+quarantine+disposed<>r.received_quantity or coalesce(length(ev),0) not between 1 and 2000 then raise exception 'invalid disposition';end if;
 select * into d from loxada_merch.return_disposition where return_id=r.id;
 if found then if (d.sellable_quantity,d.quarantined_quantity,d.disposed_quantity,d.evidence) is distinct from (sell,quarantine,disposed,ev) then raise exception 'disposition conflict';end if;return r.id;end if;
 insert into loxada_merch.return_disposition(return_id,sellable_quantity,quarantined_quantity,disposed_quantity,evidence,recorded_by) values(r.id,sell,quarantine,disposed,ev,a.id);
 if sell>0 then
 update loxada_merch.stock set on_hand=on_hand+sell where sku_id=l.sku_id;
 if not found then raise exception 'stock missing';end if;
 insert into loxada_merch.stock_movement(sku_id,return_id,delta) values(l.sku_id,r.id,sell);
 end if;
 return r.id;
end$$;
revoke all on function public.merch_dispose_return(jsonb) from public,anon,service_role;
grant execute on function public.merch_dispose_return(jsonb) to authenticated;;
