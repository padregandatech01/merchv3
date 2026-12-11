-- Match receipt lock order; canonical timestamp serialization across sessions.
alter function loxada_merch.supplier_completion_revision(uuid) set timezone to 'UTC';
CREATE OR REPLACE FUNCTION public.merch_record_supplier_completion(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare a loxada_merch.account; c loxada_merch.supplier_commitment; old loxada_merch.supplier_completion_record; state jsonb; v text; k uuid; ev text;
begin
 a:=loxada_merch.workspace_actor(); if a.role<>'administrator' then raise exception 'not authorized' using errcode='42501';end if;
 if jsonb_typeof(p_data) is distinct from 'object' or length(p_data::text)>4000 then raise exception 'invalid completion input';end if;
 k:=(p_data->>'key')::uuid;ev:=btrim(p_data->>'evidence');
 if k is null or coalesce(length(ev),0) not between 1 and 500 or coalesce(p_data->>'revision','') !~ '^[0-9a-f]{64}$' then raise exception 'current reviewed completion evidence required';end if;
 perform 1 from loxada_merch.supply_delivery where commitment_id=(p_data->>'id')::uuid order by id for update;
 select * into strict c from loxada_merch.supplier_commitment where id=(p_data->>'id')::uuid for update;
 select * into old from loxada_merch.supplier_completion_record where id=k;
 if found then
  if (old.commitment_id,old.evidence_hash,old.review_evidence,old.recorded_by) is distinct from (c.id,p_data->>'revision',ev,a.id) then raise exception 'completion replay conflict';end if;
  return k;
 end if;
 -- Serialize with payable settlement and concern commands and physical custody releases.
 perform 1 from loxada_merch.supplier_payable where commitment_id=c.id order by id for update;
 state:=loxada_merch.supplier_completion(c.id);v:=loxada_merch.supplier_completion_revision(c.id);
 if state->>'state' is distinct from 'supply_finance_reconciled' or v is distinct from p_data->>'revision' then raise exception 'supplier completion evidence changed';end if;
 select * into old from loxada_merch.supplier_completion_record where commitment_id=c.id and evidence_hash=v;
 if found then return old.id;end if;
 insert into loxada_merch.supplier_completion_record(id,commitment_id,evidence_hash,reconciliation,review_evidence,recorded_by) values(k,c.id,v,state,ev,a.id);
 return k;
end $function$;