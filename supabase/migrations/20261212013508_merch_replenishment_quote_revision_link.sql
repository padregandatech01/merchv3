-- Use versioned supplier negotiation rather than parallel duplicate inquiries.
create unique index replenishment_one_accepted_quote on loxada_merch.replenishment_review(source_quote_id) where decision='accepted';
CREATE OR REPLACE FUNCTION loxada_merch.decide_replenishment(p_actor uuid, p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog'
AS $function$
declare x loxada_merch.replenishment_review;r loxada_merch.analytics_request;q loxada_merch.supplier_quote;choice text;why text;opt jsonb;fresh jsonb;rq uuid;qty bigint;terms text;
begin
 perform loxada_merch.require_actor(p_actor,'administrator');
 if jsonb_typeof(p) is distinct from 'object' or length(p::text)>10000 then raise exception 'invalid replenishment decision';end if;
 choice:=p->>'decision';why:=btrim(p->>'rationale');
 if choice is null or choice not in('accepted','rejected','deferred') or coalesce(length(why),0) not between 1 and 2000 then raise exception 'decision and rationale required';end if;
 select * into strict r from loxada_merch.analytics_request where id=(p->>'id')::uuid and actor_id=p_actor and grant_revision=(select session_valid_after from loxada_merch.account where id=p_actor) for update;
 select * into strict x from loxada_merch.replenishment_review where request_id=r.id for update;
 if x.decision is not null then if x.decision_input is distinct from p or x.decided_by<>p_actor then raise exception 'replenishment decision already recorded';end if;return x.request_id;end if;
 if choice='accepted' then
  select * into strict q from loxada_merch.supplier_quote where id=x.source_quote_id;
  perform 1 from loxada_merch.supply_request where id=q.request_id for update;
  select * into strict q from loxada_merch.supplier_quote where id=x.source_quote_id for update;
  perform 1 from loxada_merch.sku where id=x.sku_id for update;
  if exists(select 1 from loxada_merch.replenishment_review where source_quote_id=q.id and decision='accepted') then raise exception 'quotation already linked to a replenishment decision';end if;
  fresh:=loxada_merch.replenishment_from_verified_report(r.query,r.report);
  if fresh->'recommendation' is null or fresh->'recommendation' is distinct from x.snapshot->'recommendation' or fresh->>'policy_evidence' is distinct from x.snapshot->>'policy_evidence' then raise exception 'replenishment inputs changed; analyze again';end if;
  select value into opt from jsonb_array_elements(x.snapshot->'recommendation'->'options') where value->>'budget_id'=p->>'budget_id';
  qty:=(opt->>'quantity')::bigint;
  if qty is null or qty<=0 then raise exception 'choose a positive replenishment alternative';end if;
  if qty=q.quantity then
   rq:=q.request_id;
  else
   terms:=btrim(p->>'terms');
   if coalesce(length(terms),0) not between 1 and 400 then raise exception 'new quantity requires a revision request';end if;
   perform loxada_merch.business_command(p_actor,'counter_quote',jsonb_build_object('id',q.id,'key',x.request_id,'evidence','Requested quantity: '||qty||' units. '||terms));
   rq:=q.request_id;
  end if;
 end if;
 update loxada_merch.replenishment_review set decision=choice,rationale=why,selected_option=opt,supply_request_id=rq,decision_input=p,decided_by=p_actor,decided_at=clock_timestamp() where request_id=x.request_id;
 return x.request_id;
end $function$;