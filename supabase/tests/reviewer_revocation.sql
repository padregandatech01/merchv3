begin;
do $$
declare k uuid:=gen_random_uuid();staff uuid;expiry timestamptz:=clock_timestamp()+interval '1 day';stamp timestamptz:=clock_timestamp();p jsonb;res jsonb;blocked boolean:=false;
begin
 select id into strict staff from loxada_merch.account where role='administrator' and active;
 p:=jsonb_build_object('delegation_id',k,'revoked_at',stamp,'reason_hash',repeat('a',64));
 res:=loxada_link.receive_reviewer_revocation('hq-v3-classroom',p);
 if res->>'status'<>'accepted' or res is distinct from loxada_link.receive_reviewer_revocation('hq-v3-classroom',p) then raise exception 'revocation replay';end if;
 perform loxada_link.receive_refund_delegation('hq-v3-classroom',jsonb_build_object('delegation_id',k,'staff_key',staff,'valid_until',expiry,'evidence_hash',repeat('b',64)));
 if loxada_merch.lock_reviewer_delegation(k) then raise exception 'late delegation reactivated revoked reviewer';end if;
 begin perform loxada_link.receive_reviewer_revocation('hq-v3-classroom',p||jsonb_build_object('reason_hash',repeat('c',64)));exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'changed revocation accepted';end if;
 blocked:=false;
 begin perform loxada_link.receive_reviewer_revocation('anime-v3-classroom',p);exception when raise_exception then blocked:=true;end;
 if not blocked then raise exception 'wrong peer accepted';end if;
end$$;
select 'passed: revocation replay, revocation-before-delegation, altered evidence and wrong-peer rejection' result;
rollback;