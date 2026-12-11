begin;
do $$
declare a record; b record; sku uuid; offer uuid; q uuid:=gen_random_uuid(); o uuid; m uuid; cs uuid:=gen_random_uuid(); blocked boolean:=false;line_key uuid;ret uuid:=gen_random_uuid();proposal uuid:=gen_random_uuid();pol uuid:=gen_random_uuid();old_q uuid:=gen_random_uuid();pol_data jsonb;stamp timestamptz:=clock_timestamp();r record;
begin
 select ac.auth_id,ss.id sid into strict a from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='administrator';
 select ac.auth_id,ss.id sid into strict b from loxada_merch.account ac join lateral (select id from auth.sessions where user_id=ac.auth_id and created_at>=ac.session_valid_after and (not_after is null or not_after>now()) order by created_at desc limit 1) ss on true where ac.role='buyer';
 -- Rollback-only stock fixture, not a real receipt or supplier commitment.
 with pp as (insert into loxada_merch.product(name,category,description,created_by) values('Original art print','Art prints',null,(select id from loxada_merch.account where role='administrator' limit 1)) returning id) insert into loxada_merch.sku(product_id,variant_label,code,name,category,description,rights_reference) select id,'Standard','rollback-'||gen_random_uuid(),'Original art print','Art prints',null,'test fixture' from pp returning id into sku;
 insert into loxada_merch.sku_rights(id,sku_id,rights_holder,evidence_ref,covered_version,territory,distribution,manufacture,promotion,restrictions,valid_from,valid_to,reviewed_by) values(gen_random_uuid(),sku,'Rollback fixture only','Rollback-only rights evidence','Test version','PH',true,true,true,'Test only',clock_timestamp()-interval '1 day',clock_timestamp()+interval '1 day',(select id from loxada_merch.account where role='administrator' limit 1));
 insert into loxada_merch.stock(sku_id,on_hand) values(sku,2);
 insert into loxada_merch.inventory_cost_pool(sku_id,quantity,value_minor) values(sku,2,16000);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 -- SQL-only reviewed media fixture; rolled back; not a real upload or storage-byte assertion.
 insert into loxada_merch.product_media(id,sku_id,object_path,alt_text,mime_type,asset_evidence,created_by,published_at)
 select mid,sku,sku::text||'/'||mid::text||'.png','SQL fixture','image/png','Rollback-only media readiness fixture',(select id from loxada_merch.account where role='administrator' limit 1),clock_timestamp() from (select gen_random_uuid() mid) f;
 offer:=public.merch_command('publish_offer',jsonb_build_object('id',sku,'cost',12500));
 perform public.merch_checkout_command('set_shipping','{"postal_code":"4023","cost":5000}');
 perform public.merch_checkout_command('configure_checkout','{"enabled":true,"reservation_minutes":15,"quote_minutes":10}');
 if public.merch_checkout_view()->>'enabled'<>'true' then raise exception 'configuration missing';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_checkout_command('prepare_quote',jsonb_build_object('key',old_q,'id',offer,'quantity',2,'postal_code','4023','recipient','Classroom buyer','address','Classroom address fixture'));
 pol_data:=jsonb_build_object('policy_id',pol,'window_minutes',60,'per_order_minor','30000','limit_minor','30000','public_terms','Rollback-only cancellation terms','valid_from',stamp,'valid_until',stamp+interval '1 day','approval_hash',repeat('a',64));
 perform loxada_link.receive_routine_cancel_policy('hq-v3-classroom',pol_data);
 blocked:=false;begin perform public.merch_checkout_command('place_order',jsonb_build_object('id',old_q));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'old quote accepted after policy change';end if;
 perform public.merch_checkout_command('prepare_quote',jsonb_build_object('key',q,'id',offer,'quantity',2,'postal_code','4023','recipient','Classroom buyer','address','Classroom address fixture'));
 if not exists(select 1 from jsonb_array_elements(public.merch_checkout_view()->'quotes') x where x->>'id'=q::text and x->>'total_minor'='30000') then raise exception 'quote total incorrect';end if;
 if not exists(select 1 from jsonb_array_elements(public.merch_checkout_view()->'quotes') x where x->>'id'=q::text and x->'routine_cancel_terms'->>'window_minutes'='60') then raise exception 'policy not disclosed';end if;
 o:=public.merch_checkout_command('place_order',jsonb_build_object('id',q));
 if not exists(select 1 from loxada_merch.customer_order where id=o and routine_cancel_policy_id=pol) then raise exception 'accepted version missing';end if;
 if public.merch_checkout_command('place_order',jsonb_build_object('id',q))<>o then raise exception 'checkout replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=2 and allocated=0) then raise exception 'stock reservation';end if;
 m:=public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o));
 if public.merch_checkout_command('classroom_payment',jsonb_build_object('id',o))<>m then raise exception 'payment replay';end if;
 if not exists(select 1 from loxada_merch.stock where sku_id=sku and on_hand=2 and reserved=0 and allocated=2) then raise exception 'stock allocation';end if;
 if (select sum(amount_minor) from loxada_merch.money_allocation where event_id=m)<>30000 then raise exception 'allocation mismatch';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',b.auth_id,'session_id',b.sid,'role','authenticated')::text,true);
 perform public.merch_paid_cancel_command('request_paid_cancel',jsonb_build_object('id',o,'key',cs,'evidence','Rollback-only cancellation request'));
 if public.merch_paid_cancel_command('request_paid_cancel',jsonb_build_object('id',o,'key',cs,'evidence','Rollback-only cancellation request'))<>o then raise exception 'request replay';end if;
 blocked:=false;begin perform public.merch_paid_cancel_command('approve_paid_cancel',jsonb_build_object('id',o,'evidence','not authorized'));exception when insufficient_privilege then blocked:=true;end;
 if not blocked then raise exception 'buyer approved cancellation';end if;
 blocked:=false;begin perform public.merch_process_routine_cancel(o);exception when insufficient_privilege then blocked:=true;end;
 if not blocked then raise exception 'buyer initiated routine refund';end if;
 perform set_config('request.jwt.claims',jsonb_build_object('sub',a.auth_id,'session_id',a.sid,'role','authenticated')::text,true);
 if loxada_merch.dispatch_block_reason(o)<>'cancellation_review' then raise exception 'missing hold';end if;

 if not loxada_merch.routine_cancel_eligible(o) then raise exception 'eligible cancellation blocked';end if;
 if public.merch_process_routine_cancel(o)<>o or public.merch_process_routine_cancel(o)<>o then raise exception 'routine replay';end if;
 if (select count(*) from loxada_merch.refund_operation where routine_cancel_order_id=o)<>2 or (select sum(amount_minor) from loxada_merch.refund_operation where routine_cancel_order_id=o)<>30000 or exists(select 1 from loxada_merch.refund_operation where routine_cancel_order_id=o and authority_id is not null) then raise exception 'wrong routine effect';end if;
 if exists(select 1 from loxada_merch.refund_assessment ra join loxada_merch.refund_operation op on op.proposal_id=ra.proposal_id where op.routine_cancel_order_id=o) then raise exception 'routine review required';end if;
 if not exists(select 1 from loxada_link.job where operation='refund.routine_used' and payload->>'order_id'=o::text and payload->>'amount_minor'='30000') then raise exception 'usage evidence absent';end if;
 blocked:=false;begin perform public.merch_paid_cancel_command('complete_paid_cancel',jsonb_build_object('id',o));exception when raise_exception then blocked:=true;end;
 if not blocked or not exists(select 1 from loxada_merch.stock where sku_id=sku and allocated=2 and on_hand=2) then raise exception 'premature release';end if;
 perform loxada_link.receive_routine_cancel_revocation('hq-v3-classroom',jsonb_build_object('policy_id',pol,'revoked_at',clock_timestamp(),'reason_hash',repeat('b',64)));
 if loxada_merch.current_routine_cancel_policy() is not null then raise exception 'revoked policy active';end if;
 for r in select proposal_id,id from loxada_merch.refund_operation where routine_cancel_order_id=o order by id loop
 if public.merch_finance_command('confirm_classroom_refund',jsonb_build_object('id',r.proposal_id))<>r.id or public.merch_finance_command('confirm_classroom_refund',jsonb_build_object('id',r.proposal_id))<>r.id then raise exception 'confirmation replay';end if;
 end loop;
 perform public.merch_paid_cancel_command('complete_paid_cancel',jsonb_build_object('id',o));
 if not exists(select 1 from loxada_merch.customer_order where id=o and state='cancelled') or not exists(select 1 from loxada_merch.stock where sku_id=sku and allocated=0 and reserved=0 and on_hand=2) then raise exception 'cancelled stock mismatch';end if;
 if (select count(*) from loxada_merch.refund_confirmation cf join loxada_merch.refund_operation op on op.id=cf.operation_id where op.routine_cancel_order_id=o)<>2 or exists(select 1 from loxada_merch.outbox where event_type='sale.line.fulfilled') then raise exception 'cash or recognition evidence incorrect';end if;
 if (public.merch_source_evidence_status()->>'complete')::boolean is distinct from true then raise exception 'source evidence mismatch';end if;
end $$;
select 'passed: accepted policy, stale quote rejection, buyer denial, one-admin exact routine refund, replay, revocation, verified cancellation and stock conservation' result;
rollback;