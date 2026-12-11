alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed'));
create function loxada_merch.capture_supplier_finance() returns trigger language plpgsql set search_path=pg_catalog as $$
declare pay loxada_merch.supplier_payable;
begin
 if tg_table_name='supplier_payable' then
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('supplier.payable.recognized','supplier_payable',new.id,'payable:'||new.id,jsonb_build_object('amount_minor',new.amount_minor::text,'commitment_key',new.commitment_id::text,'currency',new.currency,'due_on',new.due_on::text,'receipt_key',new.receipt_id::text,'supplier_key',new.supplier_id::text));
 elsif tg_table_name='supplier_settlement' then
 select * into strict pay from loxada_merch.supplier_payable where id=new.payable_id;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('supplier.settlement.confirmed','supplier_settlement',new.id,'settlement:'||new.id,jsonb_build_object('amount_minor',new.amount_minor::text,'currency',new.currency,'payable_key',pay.id::text,'provider_effect_key',new.provider_effect_key,'supplier_key',pay.supplier_id::text));
 else raise exception 'invalid capture table';end if;
 return new;
end$$;
revoke all on function loxada_merch.capture_supplier_finance() from public,anon,authenticated,service_role;
create trigger payable_source_evidence after insert on loxada_merch.supplier_payable for each row execute function loxada_merch.capture_supplier_finance();
create trigger settlement_source_evidence after insert on loxada_merch.supplier_settlement for each row execute function loxada_merch.capture_supplier_finance();;
