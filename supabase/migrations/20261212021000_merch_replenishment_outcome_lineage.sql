-- FR-ME01 / FR-PH06 / FR-BI23; P06/P08/P10; I04/I05/I14/I17/I19/I20/I24.
-- Trace one human replenishment decision through its exact quote decision, HQ authority,
-- binding commitment, accepted receipts, payable, invoice, settlement and completion record.
-- This is a read-only projection: it never creates procurement, authority or financial effects.

DO $guard$
BEGIN
  IF md5(pg_get_functiondef('public.merch_analytics_inputs()'::regprocedure))
     <> '7f1e4faad913c9b6be665f8c46082dea' THEN
    RAISE EXCEPTION 'merch_analytics_inputs changed; reconcile the current definition before applying replenishment outcome lineage';
  END IF;
  IF to_regprocedure('loxada_merch.replenishment_outcome(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'replenishment_outcome already exists; inspect before replacing';
  END IF;
END
$guard$;

CREATE FUNCTION loxada_merch.replenishment_outcome(p_request uuid)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  r loxada_merch.replenishment_review;
  source_quote loxada_merch.supplier_quote;
  q loxada_merch.supplier_quote;
  i loxada_merch.procurement_intent;
  c loxada_merch.supplier_commitment;
  v record;
  completion jsonb;
  completion_view jsonb;
  supplier_name text;
  quote_amount text;
  commitment_amount text;
  workflow_state text;
  has_revision_request boolean;
BEGIN
  SELECT * INTO STRICT r
  FROM loxada_merch.replenishment_review
  WHERE request_id=p_request;

  IF r.decision IS DISTINCT FROM 'accepted' THEN
    RETURN jsonb_build_object('status','not_advanced');
  END IF;

  SELECT * INTO STRICT source_quote
  FROM loxada_merch.supplier_quote
  WHERE id=r.source_quote_id;

  SELECT EXISTS (
    SELECT 1
    FROM loxada_merch.quote_negotiation_event e
    WHERE e.id=r.request_id
      AND e.quote_id=r.source_quote_id
      AND e.action='counter_quote'
  ) INTO has_revision_request;

  SELECT a.display_name INTO supplier_name
  FROM loxada_merch.account a
  WHERE a.id=source_quote.supplier_id;

  -- A changed-quantity decision authorizes only a request for a new quote.
  -- Its exact response is the child carrying this review's event ID. It must
  -- receive a fresh analysis and a separate human decision before authority.
  IF has_revision_request THEN
    SELECT * INTO q
    FROM loxada_merch.supplier_quote
    WHERE revision_of=source_quote.id
      AND revision_event_id=r.request_id;

    IF NOT FOUND THEN
      quote_amount := CASE
        WHEN source_quote.fixed_fee_minor IS NOT NULL THEN source_quote.fixed_fee_minor::text
        WHEN source_quote.unit_cost_minor IS NOT NULL THEN (source_quote.quantity::numeric*source_quote.unit_cost_minor)::text
        ELSE NULL
      END;

      RETURN jsonb_build_object(
        'status','awaiting_supplier_revision',
        'source_quote_id',source_quote.id,
        'current_quote_id',source_quote.id,
        'quote_state','revision_requested',
        'quote_quantity',source_quote.quantity,
        'quote_amount_minor',quote_amount,
        'supplier_name',supplier_name,
        'requested_quantity',nullif(r.selected_option->>'quantity','')::bigint,
        'requires_new_review',true
      );
    END IF;

    SELECT * INTO STRICT v
    FROM loxada_merch.quote_version_status
    WHERE quote_id=q.id;

    quote_amount := CASE
      WHEN q.fixed_fee_minor IS NOT NULL THEN q.fixed_fee_minor::text
      WHEN q.unit_cost_minor IS NOT NULL THEN (q.quantity::numeric*q.unit_cost_minor)::text
      ELSE NULL
    END;

    RETURN jsonb_build_object(
      'status','revision_submitted_for_review',
      'source_quote_id',source_quote.id,
      'current_quote_id',q.id,
      'quote_state',v.quote_state,
      'quote_revision_of',q.revision_of,
      'quote_quantity',q.quantity,
      'quote_unit_cost_minor',q.unit_cost_minor::text,
      'quote_fixed_fee_minor',q.fixed_fee_minor::text,
      'quote_amount_minor',quote_amount,
      'supplier_name',supplier_name,
      'supplier_decision',q.supplier_decision,
      'quote_valid_until',q.valid_until,
      'requires_new_review',true
    );
  END IF;

  -- Same-quantity selection: the exact quotation shown in the recommendation
  -- is the quotation that may proceed through normal authority.
  q := source_quote;
  SELECT * INTO STRICT v
  FROM loxada_merch.quote_version_status
  WHERE quote_id=q.id;

  IF q.intent_id IS NOT NULL THEN
    SELECT * INTO i
    FROM loxada_merch.procurement_intent
    WHERE id=q.intent_id;
  END IF;

  IF i.commitment_id IS NOT NULL THEN
    SELECT * INTO c
    FROM loxada_merch.supplier_commitment
    WHERE id=i.commitment_id;

    IF c.id IS NOT NULL THEN
      completion := loxada_merch.supplier_completion_with_record(c.id);
    END IF;
  END IF;

  quote_amount := CASE
    WHEN q.fixed_fee_minor IS NOT NULL THEN q.fixed_fee_minor::text
    WHEN q.unit_cost_minor IS NOT NULL THEN (q.quantity::numeric*q.unit_cost_minor)::text
    ELSE NULL
  END;

  commitment_amount := CASE
    WHEN c.fixed_fee_minor IS NOT NULL THEN c.fixed_fee_minor::text
    WHEN c.unit_cost_minor IS NOT NULL THEN (c.quantity::numeric*c.unit_cost_minor)::text
    ELSE NULL
  END;

  IF q.supplier_decision='declined' AND i.state IN ('requested','granted') THEN
    workflow_state := 'supplier_declined_authority_hold';
  ELSIF q.valid_until<=clock_timestamp() AND i.state IN ('requested','granted') THEN
    workflow_state := 'expired_authority_hold';
  ELSIF q.supplier_decision='declined' THEN
    workflow_state := 'supplier_declined';
  ELSIF q.declined_at IS NOT NULL THEN
    workflow_state := 'quote_declined';
  ELSIF v.quote_state='withdrawn' THEN
    workflow_state := 'quote_withdrawn';
  ELSIF v.quote_state='superseded' THEN
    workflow_state := 'quote_superseded';
  ELSIF q.intent_id IS NOT NULL AND i.id IS NULL THEN
    workflow_state := 'commitment_evidence_review';
  ELSIF i.state='requested' THEN
    workflow_state := 'awaiting_headquarters_authority';
  ELSIF i.state='granted' AND q.supplier_decision IS DISTINCT FROM 'accepted' THEN
    workflow_state := 'awaiting_supplier_acceptance';
  ELSIF i.state='granted' AND q.supplier_decision='accepted' THEN
    workflow_state := 'ready_to_bind';
  ELSIF i.state='never_bound' THEN
    workflow_state := 'authorization_released';
  ELSIF i.state='bound' AND c.id IS NULL THEN
    workflow_state := 'commitment_evidence_review';
  ELSIF completion->>'state'='evidence_review' THEN
    workflow_state := 'commitment_evidence_review';
  ELSIF completion->>'state'='supply_outstanding' THEN
    workflow_state := 'supply_outstanding';
  ELSIF completion->>'state'='finance_outstanding' THEN
    workflow_state := 'finance_outstanding';
  ELSIF completion->>'state'='concern_outstanding' THEN
    workflow_state := 'concern_outstanding';
  ELSIF completion->>'state'='supply_finance_reconciled'
        AND completion->>'record_current'='true' THEN
    workflow_state := 'completed';
  ELSIF completion->>'state'='supply_finance_reconciled' THEN
    workflow_state := 'completion_record_pending';
  ELSIF v.quote_state='expired' THEN
    workflow_state := 'quote_expired';
  ELSIF i.id IS NULL AND q.supplier_decision='accepted' THEN
    workflow_state := 'awaiting_authority_request';
  ELSE
    workflow_state := 'awaiting_supplier_response';
  END IF;

  IF completion IS NOT NULL THEN
    -- Preserve minor-unit amounts as strings across the JSON/JavaScript boundary.
    completion_view := jsonb_build_object(
      'state',completion->>'state',
      'accepted_quantity',nullif(completion->>'accepted_quantity','')::bigint,
      'cancelled_quantity',nullif(completion->>'cancelled_quantity','')::bigint,
      'outstanding_quantity',nullif(completion->>'outstanding_quantity','')::bigint,
      'pending_inspections',nullif(completion->>'pending_inspections','')::bigint,
      'quarantined_quantity',nullif(completion->>'quarantined_quantity','')::bigint,
      'gross_payable_minor',completion->>'gross_payable_minor',
      'outstanding_payable_minor',completion->>'outstanding_payable_minor',
      'due_payable_minor',completion->>'due_payable_minor',
      'confirmed_advance_minor',completion->>'confirmed_advance_minor',
      'applied_advance_minor',completion->>'applied_advance_minor',
      'unapplied_advance_minor',completion->>'unapplied_advance_minor',
      'recovered_advance_minor',completion->>'recovered_advance_minor',
      'residual_cash_minor',completion->>'residual_cash_minor',
      'credit_applied_minor',completion->>'credit_applied_minor',
      'awaiting_invoice',nullif(completion->>'awaiting_invoice','')::bigint,
      'unresolved_concerns',nullif(completion->>'unresolved_concerns','')::bigint,
      'evidence_issue',(completion->>'evidence_issue')::boolean,
      'supply_complete',(completion->>'supply_complete')::boolean,
      'recognized_finance_complete',(completion->>'recognized_finance_complete')::boolean,
      'record_current',(completion->>'record_current')::boolean,
      'completion_record_id',completion->'completion_record'->>'id',
      'completion_recorded_at',completion->'completion_record'->>'recorded_at'
    );
  END IF;

  RETURN jsonb_build_object(
    'status',workflow_state,
    'source_quote_id',source_quote.id,
    'current_quote_id',q.id,
    'quote_state',v.quote_state,
    'quote_revision_of',q.revision_of,
    'quote_quantity',q.quantity,
    'quote_unit_cost_minor',q.unit_cost_minor::text,
    'quote_fixed_fee_minor',q.fixed_fee_minor::text,
    'quote_amount_minor',quote_amount,
    'supplier_name',supplier_name,
    'supplier_decision',q.supplier_decision,
    'quote_valid_until',q.valid_until,
    'intent_id',i.id,
    'intent_state',i.state,
    'intent_amount_minor',i.amount_minor::text,
    'commitment_id',c.id,
    'commitment_quantity',c.quantity,
    'commitment_amount_minor',commitment_amount,
    'completion',completion_view
  );
END
$function$;

REVOKE ALL ON FUNCTION loxada_merch.replenishment_outcome(uuid)
FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.merch_analytics_inputs()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
DECLARE actor loxada_merch.account;
BEGIN
  actor:=loxada_merch.workspace_actor();
  IF actor.role<>'administrator' THEN
    RAISE EXCEPTION 'not authorized' USING errcode='42501';
  END IF;

  RETURN jsonb_build_object(
    'skus',
    coalesce((
      SELECT jsonb_agg(to_jsonb(x) ORDER BY x.name,x.id)
      FROM (
        SELECT s.id,s.name,s.code,r.safety_units,r.evidence policy_evidence
        FROM loxada_merch.sku s
        LEFT JOIN loxada_merch.replenishment_policy r ON r.sku_id=s.id
        ORDER BY s.name,s.id
        LIMIT 500
      ) x
    ),'[]'),
    'quotes',
    coalesce((
      SELECT jsonb_agg(to_jsonb(x) ORDER BY x.valid_until,x.id)
      FROM (
        SELECT q.id,q.sku_id,a.display_name supplier,q.quantity,q.unit_cost_minor,
               q.lead_days,q.pack_size,q.valid_until
        FROM loxada_merch.supplier_quote q
        JOIN loxada_merch.account a ON a.id=q.supplier_id AND a.active
        JOIN loxada_merch.supplier_relationship r ON r.supplier_id=a.id AND r.active
        WHERE EXISTS (
          SELECT 1 FROM loxada_merch.quote_version_status v
          WHERE v.quote_id=q.id AND v.reviewable
        )
        ORDER BY q.valid_until,q.id
        LIMIT 500
      ) x
    ),'[]'),
    'revisions',public.merch_period_revisions(),
    'decisions',
    coalesce((
      SELECT jsonb_agg(to_jsonb(x) ORDER BY x.decided_at DESC)
      FROM (
        SELECT r.request_id,r.decision,r.rationale,r.selected_option,
               r.supply_request_id,r.decided_at,s.name sku_name,r.source_quote_id,
               CASE WHEN r.decision='accepted'
                    THEN loxada_merch.replenishment_outcome(r.request_id)
                    ELSE jsonb_build_object('status','not_advanced')
               END outcome
        FROM loxada_merch.replenishment_review r
        JOIN loxada_merch.sku s ON s.id=r.sku_id
        WHERE r.decision IS NOT NULL
        ORDER BY r.decided_at DESC
        LIMIT 30
      ) x
    ),'[]'::jsonb),
    'forecasts',
    coalesce((
      SELECT jsonb_agg(to_jsonb(x) ORDER BY x.issued_at DESC)
      FROM (
        SELECT f.id,f.query->>'analysis' analysis,s.name sku_name,
               f.completed_at issued_at,f.report->>'revision_id' forecast_revision_id,
               f.report->'details'->>'model' model,
               f.report->'details'->>'forecast_units' forecast_units,
               f.report->'details'->>'forecast_start' forecast_start,
               f.report->'details'->>'forecast_end' forecast_end,
               coalesce((
                 SELECT jsonb_agg(to_jsonb(e) ORDER BY e.recorded_at DESC)
                 FROM (
                   SELECT z.actual_revision_id,z.delivered_units,z.signed_error,
                          z.absolute_error,z.recorded_at
                   FROM loxada_merch.forecast_evaluation z
                   WHERE z.forecast_request_id=f.id
                   ORDER BY z.recorded_at DESC
                   LIMIT 30
                 ) e
               ),'[]'::jsonb) evaluations
        FROM loxada_merch.analytics_request f
        JOIN loxada_merch.sku s ON s.id::text=f.query->>'sku'
        JOIN loxada_link.job j ON j.id=f.job_id AND j.state='done'
        WHERE f.completed_at IS NOT NULL
          AND f.query->>'analysis' IN ('predictive','prescriptive')
          AND f.report->>'coverage'='reconciled_snapshot'
          AND f.report->'details'->>'forecast_units' IS NOT NULL
          AND f.report->'details'->>'forecast_end' IS NOT NULL
          AND (f.completed_at AT TIME ZONE 'Asia/Manila')::date::text
              <= f.report->'details'->>'forecast_end'
        ORDER BY f.completed_at DESC
        LIMIT 30
      ) x
    ),'[]'::jsonb)
  );
END
$function$;
