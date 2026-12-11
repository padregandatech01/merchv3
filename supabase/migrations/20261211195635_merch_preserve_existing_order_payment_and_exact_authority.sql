CREATE OR REPLACE FUNCTION public.merch_checkout_view()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; cfg loxada_merch.checkout_config; result jsonb;
begin
 a:=loxada_merch.workspace_actor();select * into cfg from loxada_merch.checkout_config where singleton;
 if a.role='administrator' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'reservation_minutes',cfg.reservation_minutes,'quote_minutes',cfg.quote_minutes,'routine_cancel_terms',loxada_merch.routine_cancel_terms(loxada_merch.current_routine_cancel_policy()),'customer_terms',loxada_merch.customer_terms_view(loxada_merch.current_customer_terms()),'rates',coalesce(jsonb_agg(to_jsonb(r)),'[]')) into result from loxada_merch.shipping_rate r;
 elsif a.role='buyer' then
 select jsonb_build_object('enabled',cfg.classroom_enabled,'new_checkout_enabled',cfg.classroom_enabled and loxada_merch.current_customer_terms() is not null,'cart',coalesce((select jsonb_agg(jsonb_build_object('id',c.sku_id,'name',s.name,'quantity',c.quantity,'offer_id',c.offer_id,'unit_minor',o.unit_minor,'available',loxada_merch.has_right(c.sku_id,'distribution') and loxada_merch.product_media_ready(c.sku_id) and not loxada_merch.stock_count_hold(c.sku_id) and o.effective_from<=clock_timestamp() and (o.effective_to is null or o.effective_to>clock_timestamp()) and coalesce(st.on_hand-st.reserved-st.allocated,0)>=c.quantity) order by s.name) from loxada_merch.cart_line c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.offer o on o.id=c.offer_id left join loxada_merch.stock st on st.sku_id=c.sku_id where c.buyer_id=a.id),'[]'),'quotes',coalesce((select jsonb_agg(to_jsonb(x)) from (select q.id,coalesce((select string_agg(s.name,', ' order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id),(select s.name from loxada_merch.offer o join loxada_merch.sku s on s.id=o.sku_id where o.id=q.offer_id)) name,coalesce((select sum(quantity) from loxada_merch.quote_line where quote_id=q.id),q.quantity) quantity,q.unit_minor,q.shipping_minor,coalesce((select sum(quantity*unit_minor) from loxada_merch.quote_line where quote_id=q.id),q.quantity*q.unit_minor)+q.shipping_minor total_minor,q.expires_at,loxada_merch.customer_terms_view(q.customer_terms_id) customer_terms,(select jsonb_agg(jsonb_build_object('name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.quote_line l join loxada_merch.sku s on s.id=l.sku_id where l.quote_id=q.id) lines from loxada_merch.quote q where q.buyer_id=a.id and q.expires_at>clock_timestamp() and not exists(select 1 from loxada_merch.customer_order co where co.quote_id=q.id) order by q.expires_at desc limit 30) x),'[]')) into result;
 else raise exception 'not authorized' using errcode='42501';end if;return result;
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
 select * into strict p from loxada_merch.routine_cancel_policy where id=loxada_merch.matching_cancel_authority(o.id) for update;
 if p.id is distinct from loxada_merch.matching_cancel_authority(o.id) or not loxada_merch.routine_cancel_eligible(o.id) then raise exception 'standing cancellation unavailable; review applicable remedy and authority';end if;
 select * into strict c from loxada_merch.paid_cancellation where order_id=o.id for update;
 select money_event_id into strict ch from loxada_merch.payment_operation where order_id=o.id and state='confirmed' and provider_account_key='classroom-sandbox';
 stamp:=clock_timestamp();
 ev:='Full paid cancellation under accepted terms '||o.customer_terms_id::text||' and authority '||p.id::text;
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
