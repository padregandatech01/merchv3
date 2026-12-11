begin;
do $$
declare eid uuid;bid uuid; j loxada_link.job; b loxada_merch.export_batch; payload jsonb; blocked boolean:=false;
begin
 payload:=jsonb_build_object('currency','PHP','movement_kind','receipt','quantity','5','sku_id',gen_random_uuid()::text,'source_record_key',gen_random_uuid()::text,'unit','each');
 insert into loxada_merch.outbox(event_type,entity_type,entity_id,effect_key,payload) values('stock.movement.recorded','stock_movement',gen_random_uuid(),'rollback:'||gen_random_uuid(),payload) returning event_id into eid;
 if loxada_link.queue_manifest() is not null then raise exception 'unacknowledged event included';end if;
 -- Rollback-only fixture representing a previously verified applied disposition. This is not an HTTPS test.
 insert into loxada_merch.outbox_disposition(event_id,consumer,state,receipt_key) values(eid,'hq_dw','applied','rollback-only');
 bid:=loxada_link.queue_manifest();
 if bid is null or not exists(select 1 from loxada_merch.export_batch_member where batch_id=bid and event_id=eid) or loxada_link.queue_manifest() is not null then raise exception 'membership/replay failure';end if;
 select * into strict b from loxada_merch.export_batch where id=bid;
 select * into strict j from loxada_link.job where id=b.job_id;
 if j.payload->'members'->0->>'payload_hash'<>encode(sha256(convert_to(payload::text,'UTF8')),'hex') then raise exception 'fingerprint mismatch';end if;
 begin perform loxada_link.on_result(j,jsonb_build_object('status','accepted','batch_id',bid,'fingerprint',repeat('0',64),'count',1));exception when raise_exception then blocked:=true;end;
 if not blocked or exists(select 1 from loxada_merch.export_batch where id=bid and reconciled_at is not null) then raise exception 'wrong fingerprint accepted';end if;
end$$;
select 'passed: acknowledged-only membership, immutable batch, no duplicate membership and mismatched response rejected' result;
rollback;