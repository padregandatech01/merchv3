alter table loxada_merch.outbox drop constraint outbox_event_type_check,add check(event_type in('order.line.accepted','sale.line.fulfilled','money.verified','stock.movement.recorded','supplier.payable.recognized','supplier.settlement.confirmed','customer.refund.confirmed'));
create function loxada_merch.capture_refund_confirmation() returns trigger language plpgsql set search_path=pg_catalog as $$
declare op loxada_merch.refund_operation;pr loxada_merch.refund_proposal;
begin
 select * into strict op from loxada_merch.refund_operation where id=new.operation_id;
 select * into strict pr from loxada_merch.refund_proposal where id=op.proposal_id;
 if (new.amount_minor,new.provider_effect_key) is distinct from (op.amount_minor,op.provider_effect_key) then raise exception 'refund confirmation mismatch';end if;
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('customer.refund.confirmed','refund_operation',op.id,'refund:'||op.id,jsonb_build_object('currency','PHP','amount_minor',op.amount_minor::text,'charge_key',op.original_charge_id::text,'order_line_key',pr.order_line_id::text,'provider_effect_key',op.provider_effect_key));
 return new;
end$$;
revoke all on function loxada_merch.capture_refund_confirmation() from public,anon,authenticated,service_role;
create trigger refund_confirmed_evidence after insert on loxada_merch.refund_confirmation for each row execute function loxada_merch.capture_refund_confirmation();;
