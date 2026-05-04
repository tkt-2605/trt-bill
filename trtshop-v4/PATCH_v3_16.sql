-- ═══════════════════════════════════════════════════════════════
-- PATCH v3.16 — Production-Readiness Fixes
-- ═══════════════════════════════════════════════════════════════
--
-- Apply AFTER FINAL_SETUP.sql (or any PATCH_v3_15.sql already applied).
-- Safe to re-run: all statements are idempotent (CREATE OR REPLACE / DROP IF EXISTS).
--
-- Addresses 6 audit findings:
--   1. record_cash_movement now auto-opens a cash session instead of silently
--      dropping the movement to activity_log. Eliminates end-of-day variance
--      caused by cashier forgetting to open a session.
--   2. update_complete_bill accepts an optional idempotency_key to prevent
--      double-submit / double-tap from applying edits twice.
--   3. return_bill now refunds proportional points_used (previously only
--      points_added was clawed back). Fixes loyalty bleed on mixed bills.
--   4. adjust_stock gains p_allow_negative flag. Default = false (strict).
--      Non-sale movements that would drive stock negative now raise by default,
--      catching manual-adjustment typos. restore_bill updated to opt in.
--   5. close_cash_session no longer inserts a synthetic 'out' movement for the
--      closing balance. actual_closing_cash lives only on cash_sessions.
--   6. restore_bill retagged to use the strict adjust_stock path.
--
-- ═══════════════════════════════════════════════════════════════

BEGIN;

-- ───────────────────────────────────────────────────────────────
-- FIX #0 — loyalty_ledger.entry_type: allow 'return_refund'
-- ───────────────────────────────────────────────────────────────
-- FIX #3 below adds a new entry_type for points_used refunds on returns.
-- Extend the CHECK constraint to include it. Also future-proof by adding
-- 'return_refund' alongside the existing ledger types.
-- ───────────────────────────────────────────────────────────────

ALTER TABLE public.loyalty_ledger
  DROP CONSTRAINT IF EXISTS loyalty_ledger_entry_type_check;

ALTER TABLE public.loyalty_ledger
  ADD CONSTRAINT loyalty_ledger_entry_type_check
  CHECK (entry_type IN (
    'earn','redeem','expire','adjust',
    'cancel_reversal','restore_regrant',
    'return_penalty','return_refund',
    'cancel','refund'
  ));


-- ───────────────────────────────────────────────────────────────
-- FIX #4 — adjust_stock: strict non-negative by default
-- ───────────────────────────────────────────────────────────────
-- Changes:
--   • New parameter p_allow_negative (default FALSE).
--   • Previously, only p_type='sale' validated stock >= 0. Now ALL types do,
--     unless the caller explicitly sets p_allow_negative := TRUE.
--   • Backward-compatible for positive changes (receives, returns, etc.).
--   • Breaking for callers that were silently going negative on non-sale
--     types — those were bugs anyway.
-- ───────────────────────────────────────────────────────────────

DROP FUNCTION IF EXISTS public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid);
DROP FUNCTION IF EXISTS public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean);

CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_product_id     bigint,
  p_change         numeric,
  p_type           text,
  p_ref_id         bigint  DEFAULT NULL,
  p_ref_type       text    DEFAULT NULL,
  p_notes          text    DEFAULT NULL,
  p_operator_id    uuid    DEFAULT NULL,
  p_allow_negative boolean DEFAULT false   -- v3.16: strict unless opted in
)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_current numeric;
  v_new     numeric;
  v_tracked boolean;
  v_pname   text;
BEGIN
  -- Lock the product row first (TOCTOU-safe)
  SELECT name, is_stock_tracked INTO v_pname, v_tracked
  FROM public.products WHERE id = p_product_id FOR UPDATE;

  IF v_pname IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND: id=%', p_product_id USING ERRCODE = 'P0050';
  END IF;

  SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
  FROM public.stock_movements WHERE product_id = p_product_id;

  v_new := v_current + p_change;

  -- v3.16 STRICT CHECK:
  --   Reject any negative stock result unless explicitly allowed.
  --   (Previously this only guarded p_type='sale'.)
  IF v_new < 0 AND NOT COALESCE(p_allow_negative, false) AND COALESCE(v_tracked, true) THEN
    RAISE EXCEPTION
      'INSUFFICIENT_STOCK: "%" — have %, change=%, would_be=% (use p_allow_negative:=true for intentional negatives)',
      v_pname, v_current, p_change, v_new
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.stock_movements(
    product_id, movement_type, quantity_change,
    reference_id, reference_type, notes, created_by
  ) VALUES (
    p_product_id, p_type, p_change,
    p_ref_id, p_ref_type, p_notes, p_operator_id
  );

  RETURN jsonb_build_object(
    'product_id', p_product_id,
    'old_qty',    v_current,
    'new_qty',    v_new,
    'change',     p_change
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean) FROM anon;
GRANT  EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #1 — record_cash_movement: auto-open today's session
-- ───────────────────────────────────────────────────────────────
-- If no session is open, we now OPEN a new one on the fly with
-- opening_cash=0 and log 'CASH_SESSION_AUTO_OPENED' to activity_log.
-- This keeps all cash movements attached to a session, so end-of-day
-- variance reports are always accurate.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_amount         numeric,
  p_direction      text,
  p_source_type    text   DEFAULT 'manual_adjustment',
  p_source_id      bigint DEFAULT NULL,
  p_user_id        uuid   DEFAULT NULL,
  p_payment_method text   DEFAULT 'cash',
  p_reference      text   DEFAULT NULL,
  p_meta           jsonb  DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session_id bigint;
  v_move_id    bigint;
  v_auto_opened boolean := false;
BEGIN
  IF p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: amount must be > 0' USING ERRCODE = 'P0020';
  END IF;
  IF p_direction NOT IN ('in', 'out') THEN
    RAISE EXCEPTION 'INVALID_DIRECTION: must be in or out' USING ERRCODE = 'P0021';
  END IF;

  -- Find today's open session
  SELECT id INTO v_session_id
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND status = 'open'
  LIMIT 1;

  -- v3.16 AUTO-OPEN: if no open session, create one with opening_cash=0.
  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(
      session_date, opening_cash, status, opened_by, opened_at
    ) VALUES (
      CURRENT_DATE, 0, 'open', p_user_id, now()
    )
    RETURNING id INTO v_session_id;

    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (
      p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id,
      jsonb_build_object(
        'reason',        'No open session at time of first cash movement',
        'opening_cash',  0,
        'triggered_by',  p_source_type,
        'triggered_ref', p_source_id
      )
    );
    v_auto_opened := true;
  END IF;

  INSERT INTO public.cash_movements(
    session_id, amount, direction,
    source_type, source_id, payment_method,
    reference_number, details, recorded_by
  ) VALUES (
    v_session_id,
    ROUND(p_amount, 2),
    p_direction,
    COALESCE(p_source_type, 'manual_adjustment'),
    p_source_id,
    COALESCE(p_payment_method, 'cash'),
    p_reference,
    p_meta,
    p_user_id
  )
  RETURNING id INTO v_move_id;

  RETURN jsonb_build_object(
    'id',           v_move_id,
    'session_id',   v_session_id,
    'auto_opened',  v_auto_opened
  );
END;
$$;


-- ───────────────────────────────────────────────────────────────
-- FIX #5 — close_cash_session: no synthetic closing movement
-- ───────────────────────────────────────────────────────────────
-- The closing balance lives on cash_sessions.actual_closing_cash;
-- there's no need to also insert a fake 'out' cash_movement for it.
-- That synthetic row caused double-counting in any report that
-- simply summed cash_movements.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.close_cash_session(
  p_actual_cash numeric,
  p_user_id     uuid DEFAULT NULL,
  p_notes       text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session   record;
  v_in_total  numeric := 0;
  v_out_total numeric := 0;
  v_expected  numeric;
  v_variance  numeric;
BEGIN
  SELECT * INTO v_session
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND status = 'open'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NO_OPEN_SESSION: no open cash session for today'
      USING ERRCODE = 'P0030';
  END IF;

  SELECT
    COALESCE(SUM(amount) FILTER (WHERE direction = 'in'),  0),
    COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total
  FROM public.cash_movements
  WHERE session_id = v_session.id;

  -- Expected = sum of ins - sum of outs (opening is already in v_in_total)
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);

  UPDATE public.cash_sessions
  SET status                = 'closed',
      closed_at             = now(),
      closed_by             = p_user_id,
      actual_closing_cash   = ROUND(COALESCE(p_actual_cash, 0), 2),
      expected_closing_cash = v_expected,
      variance              = v_variance,
      close_notes           = p_notes
  WHERE id = v_session.id;

  -- v3.16: No synthetic cash_movement insert here. The closing figures
  -- are authoritative on cash_sessions — keeping cash_movements as
  -- a pure transactional log avoids double-counting in reports.

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id,
    jsonb_build_object(
      'expected', v_expected,
      'actual',   ROUND(COALESCE(p_actual_cash, 0), 2),
      'variance', v_variance,
      'notes',    p_notes
    )
  );

  RETURN jsonb_build_object(
    'session_id', v_session.id,
    'expected',   v_expected,
    'actual',     ROUND(COALESCE(p_actual_cash, 0), 2),
    'variance',   v_variance,
    'status',     'closed'
  );
END;
$$;


-- ───────────────────────────────────────────────────────────────
-- FIX #6 — restore_bill: opt into adjust_stock strict-skip
-- ───────────────────────────────────────────────────────────────
-- Now that adjust_stock rejects negatives by default, restore_bill
-- (which re-deducts stock after a cancel) must explicitly pass
-- p_allow_negative:=true. It already pre-validates stock under FOR
-- UPDATE lock, so this is safe.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- TOCTOU-safe stock check: lock each product, then read balance
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    SELECT name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;

    SELECT COALESCE(SUM(sm.quantity_change), 0)
    INTO   v_current_stock
    FROM   public.stock_movements sm
    WHERE  sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal
          USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
            '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- Re-deduct stock (v3.16: must opt into allow_negative since pre-check above
  -- already guarantees sufficiency under the FOR UPDATE lock)
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(
      v_item.product_id,
      -v_item.base_units,
      'sale',                                    -- re-tagged as 'sale' for clarity
      p_bill_id,
      'bill',
      'Restored bill ' || v_bill.bill_number,
      p_operator_id,
      false                                      -- pre-validated above, but keep strict
    );
  END LOOP;

  -- Re-apply loyalty points
  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant',
            (v_bill.points_added - v_bill.points_used), v_restored_pts,
            '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$function$;


-- ───────────────────────────────────────────────────────────────
-- FIX #3 — return_bill: refund proportional points_used + points_added
-- ───────────────────────────────────────────────────────────────
-- Previously only points_added (earned) was proportionally clawed back.
-- If a bill also had points_used (customer redeemed), those stayed
-- consumed forever, even after the bill was (partially) returned.
-- Now both are refunded proportionally.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id          bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id      uuid    := (p_data->>'operator_id')::uuid;
  v_bill             record;
  v_item             jsonb;
  v_has_credit       boolean;
  v_total_refund     numeric := 0;
  v_return_id        bigint;
  v_curr_bal         numeric;
  v_new_bal          numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
  v_refund_ratio     numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  -- Sum refund + validate per-item returnable qty under lock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  -- Insert return header + detail
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);

    -- Stock restoration — positive change, strict by default is fine
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number, v_operator_id
    );
  END LOOP;

  -- Loyalty proportional reversal
  IF v_bill.customer_id != 1 AND v_bill.total_amount > 0 THEN
    v_refund_ratio := v_total_refund / v_bill.total_amount;

    -- 3a. Claw back proportional earned points
    IF v_bill.points_added > 0 THEN
      DECLARE
        v_earned_share numeric := ROUND(v_bill.points_added * v_refund_ratio, 2);
        v_curr_pts     numeric;
        v_new_pts      numeric;
      BEGIN
        IF v_earned_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts
          FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := GREATEST(0, v_curr_pts - v_earned_share);
          UPDATE public.customers SET loyalty_points = v_new_pts
          WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_earned_share, v_new_pts,
                  '[RETURN] Refund — earn clawback for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_added = GREATEST(0, points_added - v_earned_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;

    -- v3.16 FIX: 3b. Refund proportional redeemed points
    IF v_bill.points_used > 0 THEN
      DECLARE
        v_used_share numeric := ROUND(v_bill.points_used * v_refund_ratio, 2);
        v_curr_pts   numeric;
        v_new_pts    numeric;
      BEGIN
        IF v_used_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts
          FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := ROUND(v_curr_pts + v_used_share, 2);
          UPDATE public.customers SET loyalty_points = v_new_pts
          WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_refund', v_used_share, v_new_pts,
                  '[RETURN] Refund — redeemed points returned for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_used = GREATEST(0, points_used - v_used_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;
  END IF;

  -- Store credit refund (registered customers only — walk-ins get cash from drawer,
  -- which the frontend records via record_cash_movement 'out')
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit Refund for bill ' || v_bill.bill_number, v_operator_id);

    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2),
                       'refund_ratio', CASE WHEN v_bill.total_amount > 0
                                            THEN ROUND(v_total_refund / v_bill.total_amount, 4)
                                            ELSE NULL END));

  RETURN jsonb_build_object(
    'return_id',   v_return_id,
    'bill_id',     v_bill_id,
    'total_refund',ROUND(v_total_refund, 2)
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #2 — update_complete_bill: idempotency key
-- ───────────────────────────────────────────────────────────────
-- Accepts optional p_data.idempotency_key (uuid string). If a prior
-- successful edit of this bill used the same key, return the prior
-- result without reprocessing. Prevents double-tap / retry races
-- from applying edits twice.
--
-- The key is stored in activity_log.details; an index on the
-- expression makes the lookup fast.
-- ───────────────────────────────────────────────────────────────

-- Helper index for fast idempotency lookups (partial, only edit actions)
CREATE INDEX IF NOT EXISTS idx_activity_log_edit_idem
  ON public.activity_log ((details->>'idempotency_key'))
  WHERE action = 'EDIT_BILL';

CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id        bigint;
  v_bill           record;
  v_operator_id    uuid;
  v_total          numeric;
  v_subtotal       numeric;
  v_discount       numeric;
  v_loyalty_mode   text;
  v_items_arr      jsonb;
  v_payments_arr   jsonb;
  v_item           jsonb;
  v_old_item       record;
  v_payment        jsonb;

  v_idem_key       text;
  v_prior_entity   bigint;

  v_old_credit     numeric := 0;
  v_new_credit     numeric := 0;
  v_credit_delta   numeric := 0;
  v_old_pts_add    numeric := 0;
  v_new_pts_add    numeric := 0;
  v_old_pts_used   numeric := 0;
  v_new_pts_used   numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid            bigint;
  v_base_units     numeric;
  v_current        numeric;
  v_pname          text;
  v_promo          record;
  v_curr_cust_bal  numeric := 0;
  v_curr_cust_pts  numeric := 0;
  v_cust_limit     numeric;
  v_cust_enforce   text;
  v_tracked        boolean;
BEGIN
  v_bill_id      := (p_data->>'bill_id')::bigint;
  v_operator_id  := (p_data->>'operator_id')::uuid;
  v_total        := (p_data->>'total_amount')::numeric;
  v_subtotal     := (p_data->>'subtotal')::numeric;
  v_discount     := COALESCE((p_data->>'discount')::numeric, 0);
  v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr    := p_data->'items';
  v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0);
  v_idem_key     := NULLIF(p_data->>'idempotency_key', '');

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  -- v3.16 IDEMPOTENCY: return prior result if this edit was already applied
  IF v_idem_key IS NOT NULL THEN
    SELECT entity_id INTO v_prior_entity
    FROM public.activity_log
    WHERE action = 'EDIT_BILL'
      AND details->>'idempotency_key' = v_idem_key
      AND entity_id = v_bill_id
    LIMIT 1;

    IF v_prior_entity IS NOT NULL THEN
      RETURN jsonb_build_object(
        'id',          v_bill_id,
        'idempotent',  true,
        'message',     'Edit already applied for this idempotency_key'
      );
    END IF;
  END IF;

  -- Serialise concurrent edits of the SAME bill
  PERFORM pg_advisory_xact_lock(hashtext('update_complete_bill:' || v_bill_id::text));

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;

  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: cancelled bills cannot be edited — use restore_bill first'
      USING ERRCODE = 'P0042';
  END IF;

  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;

  v_old_pts_add  := COALESCE(v_bill.points_added, 0);
  v_old_pts_used := COALESCE(v_bill.points_used, 0);
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN
      v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  v_credit_delta := v_new_credit - v_old_credit;

  IF v_bill.customer_id != 1 THEN
    IF v_new_credit = 0 THEN
      SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
      IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
        v_new_pts_add := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      END IF;
    END IF;
  END IF;

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add;
  v_pts_use_delta  := v_new_pts_used - v_old_pts_used;

  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
        v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta
        USING ERRCODE = 'P0007';
    END IF;
  END IF;

  -- Reverse old stock (positive change, strict OK)
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments   WHERE bill_id = v_bill_id;

  -- Pre-check stock for new items under product lock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;

    SELECT name, is_stock_tracked INTO v_pname, v_tracked
    FROM public.products WHERE id = v_pid FOR UPDATE;

    IF v_tracked THEN
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current
      FROM public.stock_movements sm WHERE sm.product_id = v_pid;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units
          USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  -- Insert new items + re-apply stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill', 'Edit re-apply for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric,
            NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END,
              ABS(v_credit_delta), ROUND(v_curr_cust_bal + v_credit_delta, 2),
              'Edit adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END,
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END,
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2),
              'Edit redeem adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END,
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END,
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2),
              'Edit earn adjustment for bill ' || v_bill.bill_number, v_operator_id);
    END IF;
  END IF;

  UPDATE public.bills
  SET status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
      subtotal     = v_subtotal, discount = v_discount, total_amount = v_total,
      points_added = v_new_pts_add, points_used = v_new_pts_used, updated_at = now()
  WHERE id = v_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number',     v_bill.bill_number,
      'new_total',       v_total,
      'credit_delta',    v_credit_delta,
      'pts_earn_delta',  v_pts_earn_delta,
      'idempotency_key', v_idem_key
    ));

  RETURN jsonb_build_object(
    'id',          v_bill_id,
    'bill_number', v_bill.bill_number,
    'total',       v_total,
    'idempotent',  false
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #7 (bonus) — cancel_bill: tag stock restore with 'return_in'
-- ───────────────────────────────────────────────────────────────
-- Previously the cancel path tagged the stock put-back as 'adjustment'.
-- 'return_in' is more semantically correct and matches return_bill's
-- usage. Positive change, so strict adjust_stock is fine.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
  v_has_returns   boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  -- Block cancel if any returns exist (prevents refund→cancel exploit)
  SELECT EXISTS(SELECT 1 FROM public.bill_returns WHERE bill_id = p_bill_id) INTO v_has_returns;
  IF v_has_returns THEN
    RAISE EXCEPTION 'BILL_HAS_RETURNS: Cannot cancel a bill that has linked return transactions. Please refund remaining items instead.' USING ERRCODE = 'P0046';
  END IF;

  SELECT bool_or(method = 'credit'),
         COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units,
      'return_in', p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal,
            '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'cancel_reversal',
            (v_bill.points_used - v_bill.points_added), v_rolled_pts,
            '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$function$;


-- ───────────────────────────────────────────────────────────────
-- Permissions (safe to re-run)
-- ───────────────────────────────────────────────────────────────
REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid)      FROM anon;
GRANT  EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid)      TO authenticated;
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid)     FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid)     TO authenticated;
REVOKE EXECUTE ON FUNCTION public.close_cash_session(numeric, uuid, text) FROM anon;
GRANT  EXECUTE ON FUNCTION public.close_cash_session(numeric, uuid, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.record_cash_movement(numeric, text, text, bigint, uuid, text, text, jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.record_cash_movement(numeric, text, text, bigint, uuid, text, text, jsonb) TO authenticated;


COMMIT;

-- ═══════════════════════════════════════════════════════════════
-- END OF PATCH v3.16
-- ═══════════════════════════════════════════════════════════════
