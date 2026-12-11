CREATE OR REPLACE FUNCTION loxada_merch.accept_checkout(p_actor uuid, p_quote uuid, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare q quote; existing customer_order; r record; result uuid; line_id uuid; net bigint; total bigint; duration integer;
begin
 perform loxada_merch.require_actor(p_actor,'buyer');
 if p_key is null or length(trim(p_key)) not between 1 and 128 then raise exception 'invalid operation key';end if;
 select * into strict q from quote where id=p_quote and buyer_id=p_actor for update;
 select * into existing from customer_order where buyer_id=p_actor and operation_key=p_key;
 if found then if existing.quote_id<>p_quote then raise exception 'checkout key conflict';end if;return existing.id;end if;
 if q.routine_cancel_policy_id is distinct from loxada_merch.current_routine_cancel_policy() then raise exception 'cancellation terms changed; review a new quote';end if;
 if q.expires_at<=clock_timestamp() then raise exception 'quote expired';end if;
 select reservation_minutes into duration from checkout_config where singleton;
 if duration is null then raise exception 'reservation configuration required';end if;
 if q.offer_id is not null then
  insert into quote_line select q.id,o.sku_id,o.id,q.quantity,q.unit_minor from offer o where o.id=q.offer_id on conflict do nothing;
 end if;
 select sum(quantity*unit_minor) into total from quote_line where quote_id=q.id;
 if total is null then raise exception 'empty quote';end if;
 -- Acquire all offer and stock locks in deterministic SKU order, revalidate each line.
 for r in select ql.*,o.effective_from,o.effective_to,o.unit_minor current_price,o.sku_id current_sku from quote_line ql join offer o on o.id=ql.offer_id where ql.quote_id=q.id order by ql.sku_id for share of o loop
  perform loxada_merch.require_distribution(r.sku_id);
  if r.current_sku<>r.sku_id or r.current_price<>r.unit_minor or r.effective_from>clock_timestamp() or (r.effective_to is not null and r.effective_to<=clock_timestamp()) then raise exception 'offer changed';end if;
  update stock set reserved=reserved+r.quantity where sku_id=r.sku_id and on_hand-reserved-allocated>=r.quantity;
  if not found then raise exception 'insufficient stock';end if;
 end loop;
 perform pg_advisory_xact_lock(80451330);
 if q.routine_cancel_policy_id is distinct from loxada_merch.current_routine_cancel_policy() then raise exception 'cancellation terms changed; review a new quote';end if;
 insert into customer_order(quote_id,buyer_id,operation_key,accepted_at,expires_at,shipping_minor,total_minor,currency,delivery_snapshot,state,routine_cancel_policy_id)
 values(q.id,p_actor,p_key,clock_timestamp(),clock_timestamp()+make_interval(mins=>duration),q.shipping_minor,total+q.shipping_minor,'PHP',q.delivery_snapshot,'awaiting_payment',q.routine_cancel_policy_id) returning id into result;
 insert into payment_operation(order_id,provider_account_key,effect_key,requested_minor,currency,state) values(result,'classroom-sandbox','classroom-order:'||result,total+q.shipping_minor,'PHP','requested');
 for r in select * from quote_line where quote_id=q.id order by sku_id loop
  net:=r.quantity*r.unit_minor;
  insert into order_line(order_id,sku_id,offer_id,quantity,unit_minor) values(result,r.sku_id,r.offer_id,r.quantity,r.unit_minor) returning id into line_id;
  insert into stock_claim values(result,r.sku_id,r.quantity,'reserved');
  insert into obligation(order_id,kind,amount_minor,order_line_id) values(result,'item',net,line_id);
  insert into outbox(event_type,entity_type,entity_id,effect_key,payload) values('order.line.accepted','order_line',line_id,'accept:'||line_id,jsonb_build_object('order_id',result::text,'customer_key',p_actor::text,'sku_id',r.sku_id::text,'offer_version_id',r.offer_id::text,'quantity',r.quantity::text,'unit','each','net_minor',net::text,'currency','PHP'));
 end loop;
 if q.shipping_minor>0 then insert into obligation(order_id,kind,amount_minor) values(result,'shipping',q.shipping_minor);end if;
 -- Remove only the accepted, unchanged cart quantities; other cart edits survive.
 delete from cart_line c using quote_line ql where ql.quote_id=q.id and c.buyer_id=p_actor and c.sku_id=ql.sku_id and c.offer_id=ql.offer_id and c.quantity=ql.quantity;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION loxada_merch.snapshot_routine_cancel_policy()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
begin
 new.routine_cancel_policy_id:=loxada_merch.current_routine_cancel_policy();return new;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_process_routine_cancel(p_order uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;o loxada_merch.customer_order;c loxada_merch.paid_cancellation;p loxada_merch.routine_cancel_policy;u loxada_merch.routine_cancel_use;b loxada_merch.obligation;ch uuid;pr uuid;ev text;hash text;stamp timestamptz:=clock_timestamp();
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select * into strict o from loxada_merch.customer_order where id=p_order for update;
 select * into u from loxada_merch.routine_cancel_use where order_id=o.id;if found then return o.id;end if;
 select * into strict p from loxada_merch.routine_cancel_policy where id=o.routine_cancel_policy_id for update;
 if not loxada_merch.routine_cancel_eligible(o.id) then raise exception 'standing cancellation unavailable; review applicable remedy and authority';end if;
 select * into strict c from loxada_merch.paid_cancellation where order_id=o.id for update;
 select money_event_id into strict ch from loxada_merch.payment_operation where order_id=o.id and state='confirmed' and provider_account_key='classroom-sandbox';
 stamp:=clock_timestamp();
 ev:='Full paid cancellation under accepted policy '||p.id::text;
 insert into loxada_merch.routine_cancel_use(order_id,policy_id,amount_minor,charge_id,actor_id,used_at) values(o.id,p.id,o.total_minor,ch,a.id,stamp);
 for b in select * from loxada_merch.obligation where order_id=o.id order by id for update loop
  pr:=gen_random_uuid();hash:=encode(sha256(convert_to(jsonb_build_object('case',c.case_id,'line',b.order_line_id,'return',null,'charge',ch,'obligation',b.id,'amount_minor',b.amount_minor,'currency','PHP','evidence',ev)::text,'UTF8')),'hex');
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by,state) values(pr,c.case_id,b.order_line_id,ch,b.id,b.amount_minor,'PHP',ev,hash,a.id,'routine_authorized');
  insert into loxada_merch.refund_operation(proposal_id,routine_cancel_order_id,actor_id,original_charge_id,obligation_id,amount_minor,provider_effect_key) values(pr,o.id,a.id,ch,b.id,b.amount_minor,'classroom-refund:'||pr);
 end loop;
 update loxada_merch.paid_cancellation set state='approved',decision_by=a.id,decision_evidence=ev,decided_at=stamp where order_id=o.id;
 perform loxada_link.enqueue('hq-v3-classroom','refund.routine_used',o.id::text,jsonb_build_object('policy_id',p.id,'order_id',o.id,'amount_minor',o.total_minor::text,'currency','PHP','approval_hash',p.approval_hash,'used_at',stamp));
 return o.id;
end$function$;;
