-- P07/P09: paid stock stays allocated while a material remedy or rights issue is outstanding.
create function loxada_merch.dispatch_block_reason(p_order uuid) returns text language sql stable set search_path=pg_catalog as $$
 select case
 when exists(select 1 from loxada_merch.refund_proposal p join loxada_merch.customer_case c on c.id=p.case_id where c.order_id=p_order and (p.state<>'withdrawn' or exists(select 1 from loxada_merch.refund_operation op where op.proposal_id=p.id))) then 'financial_remedy'
 when exists(select 1 from loxada_merch.order_line l where l.order_id=p_order and not loxada_merch.has_right(l.sku_id,'distribution')) then 'rights_review'
 else null end
$$;
revoke all on function loxada_merch.dispatch_block_reason(uuid) from public,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION loxada_merch.dispatch(p_actor uuid, p_order uuid, p_evidence text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'loxada_merch'
AS $function$
declare o customer_order;c stock_claim;s shipment;result uuid;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 select * into strict o from customer_order where id=p_order for update;
 select * into s from shipment where order_id=p_order;
 if found then if s.dispatch_evidence is distinct from p_evidence then raise exception 'dispatch conflict';end if;return s.id;end if;
 if o.state<>'paid' then raise exception 'order not paid';end if;
 if coalesce(length(trim(p_evidence)),0) not between 1 and 500 then raise exception 'dispatch evidence required';end if;
 -- Lock the same order as proposal creation, then lock SKUs in stable order to serialize rights revocation.
 perform 1 from sku where id in(select sku_id from order_line where order_id=p_order) order by id for update;
 if loxada_merch.dispatch_block_reason(p_order) is not null then raise exception 'dispatch held for financial or rights review';end if;
 insert into shipment(order_id,dispatch_evidence,dispatched_by) values(p_order,p_evidence,p_actor) returning id into result;
 for c in select * from stock_claim where order_id=p_order order by sku_id for update loop
  if c.state<>'allocated' then raise exception 'claim not allocated';end if;
  update stock set on_hand=on_hand-c.quantity,allocated=allocated-c.quantity where sku_id=c.sku_id;
  insert into stock_movement(sku_id,shipment_id,delta) values(c.sku_id,result,-c.quantity);
  insert into shipment_line(shipment_id,order_line_id,quantity) select result,id,c.quantity from order_line where order_id=p_order and sku_id=c.sku_id;
 end loop;
 update stock_claim set state='consumed' where order_id=p_order;
 update customer_order set state='dispatched' where id=p_order;
 return result;
end$function$;
CREATE OR REPLACE FUNCTION public.merch_remedy_command(p_action text, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account;c loxada_merch.customer_case;l loxada_merch.order_line;o loxada_merch.customer_order;rt loxada_merch.customer_return;pr loxada_merch.refund_proposal;k uuid;qty bigint;msg text;amount_value bigint;ob uuid;charge uuid;paid bigint;cap bigint;
begin
 a:=loxada_merch.workspace_actor();
 if a.role not in ('buyer','administrator') then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>10000 then raise exception 'invalid remedy input';end if;
 msg:=trim(p_data->>'evidence');k:=(p_data->>'key')::uuid;
 if p_action='request_return' then
  if a.role<>'buyer' then raise exception 'not authorized' using errcode='42501';end if;
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and buyer_id=a.id and state<>'resolved' for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select * into strict o from loxada_merch.customer_order where id=l.order_id and buyer_id=a.id and state='delivered';
  qty:=(p_data->>'quantity')::bigint;
  select * into rt from loxada_merch.customer_return where id=k;
  if found then if (rt.case_id,rt.order_line_id,rt.buyer_id,rt.requested_quantity,rt.request_reason) is distinct from (c.id,l.id,a.id,qty,msg) then raise exception 'return replay conflict';end if;return k;end if;
  if qty is null or qty<=0 or qty+coalesce((select sum(case when state in('received','inspected') then received_quantity else requested_quantity end) from loxada_merch.customer_return where order_line_id=l.id and state<>'declined'),0)>l.quantity then raise exception 'return exceeds delivered line';end if;
  insert into loxada_merch.customer_return(id,case_id,order_line_id,buyer_id,requested_quantity,request_reason) values(k,c.id,l.id,a.id,qty,msg);return k;
 end if;
 if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if p_action='propose_refund' then
  select * into strict c from loxada_merch.customer_case where id=(p_data->>'id')::uuid and state<>'resolved' for update;
  select * into strict o from loxada_merch.customer_order where id=c.order_id for update;
  select * into strict l from loxada_merch.order_line where id=(p_data->>'line')::uuid and order_id=c.order_id for update;
  select m.id,obligation.id,ma.amount_minor into strict charge,ob,paid from loxada_merch.money_event m join loxada_merch.money_allocation ma on ma.event_id=m.id join loxada_merch.obligation obligation on obligation.id=ma.obligation_id where m.order_id=c.order_id and m.signed_minor>0 and obligation.order_line_id=l.id;
  amount_value:=(p_data->>'cost')::bigint;
  if nullif(p_data->>'return_id','') is not null then
   select * into strict rt from loxada_merch.customer_return where id=(p_data->>'return_id')::uuid and case_id=c.id and order_line_id=l.id and state='inspected';
   cap:=least(paid,rt.eligible_quantity*l.unit_minor);
  else cap:=paid;end if;
  select * into pr from loxada_merch.refund_proposal where id=k;
  if found then if (pr.case_id,pr.order_line_id,pr.return_id,pr.amount_minor,pr.evidence,pr.proposed_by) is distinct from (c.id,l.id,rt.id,amount_value,msg,a.id) then raise exception 'refund proposal replay conflict';end if;return k;end if;
  if amount_value is null or amount_value<=0 or amount_value>cap or amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where obligation_id=ob and state='awaiting_independent_review'),0)>paid then raise exception 'refund exceeds original allocation';end if;
  if rt.id is not null and amount_value+coalesce((select sum(amount_minor) from loxada_merch.refund_proposal where return_id=rt.id and state='awaiting_independent_review'),0)>cap then raise exception 'refund exceeds inspected quantity';end if;
  insert into loxada_merch.refund_proposal(id,case_id,order_line_id,return_id,original_charge_id,obligation_id,amount_minor,currency,evidence,evidence_hash,proposed_by)
  values(k,c.id,l.id,rt.id,charge,ob,amount_value,'PHP',msg,encode(sha256(convert_to(jsonb_build_object('case',c.id,'line',l.id,'return',rt.id,'charge',charge,'obligation',ob,'amount_minor',amount_value,'currency','PHP','evidence',msg)::text,'UTF8')),'hex'),a.id);
  update loxada_merch.customer_case set state='escalated',updated_at=clock_timestamp() where id=c.id;return k;
 end if;
 select * into strict rt from loxada_merch.customer_return where id=(p_data->>'id')::uuid for update;
 if coalesce(length(msg),0) not between 1 and 2000 then raise exception 'evidence required';end if;
 if p_action in ('authorize_return','decline_return') then
  if rt.state<>'requested' then raise exception 'return already decided';end if;
  update loxada_merch.customer_return set state=case when p_action='authorize_return' then 'authorized' else 'declined' end,decision_by=a.id,decision_at=clock_timestamp(),policy_evidence=msg where id=rt.id;
 elsif p_action='receive_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'authorized' or qty is null or qty<0 or qty>rt.requested_quantity then raise exception 'invalid physical receipt';end if;
  update loxada_merch.customer_return set state='received',received_quantity=qty,received_by=a.id,received_at=clock_timestamp(),receipt_evidence=msg where id=rt.id;
 elsif p_action='inspect_return' then
  qty:=(p_data->>'quantity')::bigint;
  if rt.state<>'received' or qty is null or qty<0 or qty>rt.received_quantity then raise exception 'invalid inspection';end if;
  -- Physical goods remain segregated pending disposition. No automatic restock or cash.
  update loxada_merch.customer_return set state='inspected',eligible_quantity=qty,inspected_by=a.id,inspected_at=clock_timestamp(),inspection_evidence=msg where id=rt.id;
 else raise exception 'invalid action';end if;
 return rt.id;
end$function$;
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
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.name,s.category,s.description,o.id offer_id,o.unit_minor,(st.on_hand-st.reserved-st.allocated>0) available from loxada_merch.sku s join loxada_merch.offer o on o.sku_id=s.id join loxada_merch.stock st on st.sku_id=s.id where loxada_merch.has_right(s.id,'distribution') and o.effective_from<=now() and (o.effective_to is null or o.effective_to>now()) and st.on_hand-st.reserved-st.allocated>0 order by s.name limit 200) x;
  elsif a.role='administrator' then
   select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select s.id,s.code,s.name,s.category,s.description,s.rights_reference,s.product_id,s.variant_label,s.size_label,coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'alt',m.alt_text,'published',m.published_at is not null,'withdrawn',m.withdrawn_at is not null,'evidence',m.asset_evidence) order by m.created_at,m.id) from loxada_merch.product_media m where m.sku_id=s.id),'[]') media,(select value_minor from loxada_merch.inventory_cost_pool where sku_id=s.id) inventory_cost_minor,coalesce(st.on_hand,0) on_hand,coalesce(st.reserved,0) reserved,coalesce(st.allocated,0) allocated,o.unit_minor from loxada_merch.sku s left join loxada_merch.stock st on st.sku_id=s.id left join lateral (select unit_minor from loxada_merch.offer where sku_id=s.id and effective_from<=now() and (effective_to is null or effective_to>now()) order by effective_from desc limit 1) o on true order by s.name limit 200) x;
  else
   raise exception 'supplier catalog not available' using errcode='42501';
  end if;
 when 'requests' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select r.id,s.name,r.quantity,r.specifications,r.required_by,ac.display_name supplier,ac.role supplier_role,r.supplier_id from loxada_merch.supply_request r join loxada_merch.sku s on s.id=r.sku_id join loxada_merch.account ac on ac.id=r.supplier_id where a.role='administrator' or (r.supplier_id=a.id and exists(select 1 from loxada_merch.supplier_relationship where supplier_id=a.id and active)) order by r.created_at desc limit 200) x;
 when 'relationships' then
  if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select ac.id,ac.display_name name,ac.role,coalesce(r.active,false) eligible,r.evidence,r.reviewed_at from loxada_merch.account ac left join loxada_merch.supplier_relationship r on r.supplier_id=ac.id where ac.role in ('wholesale_supplier','commission_supplier') and ac.active order by ac.display_name limit 200) x;
 when 'quotes' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501'; end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select q.id,q.quantity,q.unit_cost_minor,q.terms,q.valid_until,q.declined_at,q.intent_id,q.request_id,q.lead_days,q.pack_size,q.rights_terms,q.payment_due_days,q.supplier_decision,s.name,ac.display_name supplier,i.state intent_state from loxada_merch.supplier_quote q join loxada_merch.sku s on s.id=q.sku_id join loxada_merch.account ac on ac.id=q.supplier_id left join loxada_merch.procurement_intent i on i.id=q.intent_id where a.role='administrator' or q.supplier_id=a.id order by q.created_at desc limit 200) x;
 when 'supply' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select c.id,s.name,ac.display_name supplier,c.quantity,c.unit_cost_minor,coalesce((select sum(quantity) from loxada_merch.receipt where commitment_id=c.id),0) received,coalesce((select jsonb_agg(jsonb_build_object('id',d.id,'quantity',d.quantity,'evidence',d.evidence,'inspected',d.inspected_at is not null,'accepted_quantity',d.accepted_quantity,'observed_quantity',d.observed_quantity,'observation_evidence',d.observation_evidence,'rejected_disposition',d.rejected_disposition,'rejection_reason',d.rejection_reason) order by d.submitted_at) from loxada_merch.supply_delivery d where d.commitment_id=c.id),'[]') deliveries from loxada_merch.supplier_commitment c join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=c.supplier_id where a.role='administrator' or c.supplier_id=a.id order by c.bound_at desc limit 200) x;
 when 'settlement' then
  if a.role not in ('administrator','wholesale_supplier','commission_supplier') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select p.id,s.name,ac.display_name supplier,p.amount_minor,p.due_on,r.quantity,i.invoice_ref,ss.confirmed_at,case when ss.id is not null then 'settled' when i.id is not null then 'invoiced' else 'awaiting_invoice' end state,case when a.role='administrator' then cfg.supplier_sandbox_enabled else false end sandbox_enabled from loxada_merch.supplier_payable p join loxada_merch.receipt r on r.id=p.receipt_id join loxada_merch.supplier_commitment c on c.id=p.commitment_id join loxada_merch.sku s on s.id=c.sku_id join loxada_merch.account ac on ac.id=p.supplier_id cross join loxada_merch.checkout_config cfg left join loxada_merch.supplier_invoice i on i.payable_id=p.id left join loxada_merch.supplier_settlement ss on ss.payable_id=p.id where a.role='administrator' or p.supplier_id=a.id order by p.due_on,p.id limit 200) x;
 when 'orders' then
  if a.role not in ('administrator','buyer') then raise exception 'not authorized' using errcode='42501';end if;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]') into j from (select o.id,o.state,case when o.state='paid' then loxada_merch.dispatch_block_reason(o.id) end dispatch_hold,o.total_minor,o.accepted_at,o.expires_at,o.delivery_snapshot, (select string_agg(s.name,', ' order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) name,(select sum(quantity) from loxada_merch.order_line where order_id=o.id) quantity,(select jsonb_agg(jsonb_build_object('id',l.id,'name',s.name,'quantity',l.quantity,'unit_minor',l.unit_minor) order by s.name) from loxada_merch.order_line l join loxada_merch.sku s on s.id=l.sku_id where l.order_id=o.id) lines,sh.dispatch_evidence,sh.delivery_evidence,case when a.role='administrator' then ac.display_name end buyer from loxada_merch.customer_order o join loxada_merch.account ac on ac.id=o.buyer_id left join loxada_merch.shipment sh on sh.order_id=o.id where a.role='administrator' or o.buyer_id=a.id order by o.accepted_at desc limit 200) x;
 else raise exception 'invalid section';
 end case;
 return j;
end $function$;
CREATE OR REPLACE FUNCTION public.merch_work_queue()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; result jsonb;
begin
 a:=loxada_merch.workspace_actor();if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 select coalesce(jsonb_agg(to_jsonb(w) order by priority),'[]') into result from (
 select 1 priority,'quotes' section,'Review supplier quotations' name,count(*) quantity from loxada_merch.supplier_quote q where q.intent_id is null and q.declined_at is null and q.valid_until>clock_timestamp()
 union all select 2,'quotes','Bind accepted authorized commitments',count(*) from loxada_merch.supplier_quote q join loxada_merch.procurement_intent i on i.id=q.intent_id join loxada_merch.authority_evidence e on e.id=i.hold_id where i.state='granted' and q.supplier_decision='accepted' and q.valid_until>clock_timestamp() and e.expires_at>clock_timestamp()
 union all select 3,'supply','Inspect incoming shipments',count(*) from loxada_merch.supply_delivery where inspected_at is null
 union all select 4,'orders','Dispatch paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is null
 union all select 4,'orders','Review held paid orders',count(*) from loxada_merch.customer_order where state='paid' and loxada_merch.dispatch_block_reason(id) is not null
 union all select 5,'orders','Confirm dispatched deliveries',count(*) from loxada_merch.customer_order where state='dispatched'
 union all select 6,'cases','Investigate unresolved cases',count(*) from loxada_merch.customer_case where state in('open','investigating','escalated')
 union all select 7,'orders','Release expired unpaid reservations',count(*) from loxada_merch.customer_order where state='awaiting_payment' and expires_at<=clock_timestamp()
 ) w where quantity>0;
 return result;
end$function$;;
