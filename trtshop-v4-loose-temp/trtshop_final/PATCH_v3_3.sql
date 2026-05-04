-- ============================================================
-- TRT ShopOS  ·  PATCH v3.3
-- Run ONCE, after PATCH_v3_2.sql has been applied.
-- Safe to re-run (OR REPLACE throughout).
--
-- Fixes:
--   FIX-01  create_complete_bill — accept payments[] array,
--           store one row per payment method, derive credit
--           presence from the array instead of single v_method.
--   FIX-02  cancel_bill — remove LEFT JOIN payments (crashes
--           on split bills with >1 payment row). Query payments
--           separately after locking.
--   FIX-03  restore_bill — same fix as cancel_bill.
--   FIX-04  return_bill — same fix as cancel_bill.
--   FIX-05  reverse_purchase_order — new atomic RPC replacing
--           the multi-step JS in Other.jsx reversePO().
-- ============================================================

BEGIN;

-- ============================================================
-- FIX-01  create_complete_bill — payments[] array support
-- The frontend sends:
--   payments: [{method, amount, reference_number}, ...]
-- Previously the RPC read p_data->>'pay_method' (single string)
-- and inserted one payments row. Now it iterates the array.
-- Backward-compatible: if payments array is absent or empty,
-- falls back to reading pay_method as before.
-- ============================================================

CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id         bigint;
  v_bill_number     text;
  v_yr              text;
  v_cust_id         bigint;
  v_total           numeric;
  v_subtotal        numeric;
  v_discount        numeric;
  v_operator_id     uuid;
  v_idempotency_key uuid;
  v_item            jsonb;
  v_payment         jsonb;
  v_loyalty_mode    text;
  v_points_used     numeric;
  v_promo           record;
  v_points_added    numeric := 0;
  v_cust_balance    numeric;
  v_new_balance     numeric;
  v_existing        record;
  -- derived from payments array
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_payments_arr    jsonb;
  v_fallback_method text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key', '')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode', 'none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);

  -- Normalise payments: accept array or fall back to single pay_method
  v_payments_arr    := p_data->'payments';
  v_fallback_method := p_data->>'pay_method';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    IF v_fallback_method IS NULL THEN
      RAISE EXCEPTION 'MISSING_PAYMENT: supply payments[] array or pay_method'
        USING ERRCODE = 'P0013';
    END IF;
    v_payments_arr := jsonb_build_array(
      jsonb_build_object('method', v_fallback_method, 'amount', v_total)
    );
  END IF;

  -- Validate every payment method and sum credit portion
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN
       ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method'
        USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit    := true;
      v_credit_amount := v_credit_amount +
        COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency check
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number,
        'idempotent', true
      );
    END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0'
      USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against bill of %',
      v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      -- Lock the product explicitly first
      SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_pid FOR UPDATE;
      
      -- Then aggregate
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current
      FROM public.stock_movements sm
      WHERE sm.product_id = v_pid;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
          v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Step 3: Insert bill header
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status,
    subtotal, discount, total_amount,
    source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, 'paid',
    v_subtotal, v_discount, v_total,
    'pos', v_idempotency_key, v_operator_id
  )
  RETURNING id INTO v_bill_id;

  -- Step 4: Items + stock deduction
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id,
      (v_item->>'product_id')::bigint,
       v_item->>'sale_unit',
      (v_item->>'qty')::numeric,
      (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric,
      (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint,
      NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill',
      'Bill ' || v_bill_number, v_operator_id
    );
  END LOOP;

  -- Step 5: Insert one payments row per method in the array
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (
      v_bill_id,
      v_payment->>'method',
      (v_payment->>'amount')::numeric,
      NULLIF(v_payment->>'reference_number', '')
    );
  END LOOP;

  -- Step 6: Credit ledger — for the credit portion only
  IF v_has_credit AND v_cust_id != 1 THEN
    SELECT balance, credit_limit, credit_enforcement
    INTO   v_cust_balance
    FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

    v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement
      INTO   v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION
          'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
          v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_cust_id, v_bill_id, 'debit', v_credit_amount,
      ROUND(v_new_balance, 2),
      'Bill ' || v_bill_number, v_operator_id
    );
    UPDATE public.customers
    SET balance = ROUND(v_new_balance, 2) WHERE id = v_cust_id;
  ELSE
    -- Lock customer row for loyalty steps even when no credit
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- Step 7: Loyalty points
  IF v_cust_id != 1 THEN
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_cust_id;
        IF v_curr_pts < v_points_used THEN
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %',
            v_curr_pts, v_points_used USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change,
          balance_after, notes, created_by
        ) VALUES (
          v_cust_id, v_bill_id, 'redeem', -v_points_used,
          ROUND(v_curr_pts - v_points_used, 2),
          'Redeemed on bill ' || v_bill_number, v_operator_id
        );
        UPDATE public.customers
        SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2)
        WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active
       AND v_loyalty_mode IN ('earn','points')
       AND v_total >= v_promo.threshold_amount
    THEN
      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      DECLARE v_curr_pts numeric; v_expires timestamptz;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_cust_id;
        v_expires := NOW() + (v_promo.points_expiry_days || ' days')::interval;
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change,
          balance_after, notes, expires_at, created_by
        ) VALUES (
          v_cust_id, v_bill_id, 'earn', v_points_added,
          ROUND(v_curr_pts + v_points_added, 2),
          'Earned on bill ' || v_bill_number, v_expires, v_operator_id
        );
        UPDATE public.customers
        SET loyalty_points        = ROUND(v_curr_pts + v_points_added, 2),
            loyalty_points_expiry = v_expires
        WHERE id = v_cust_id;
      END;
    END IF;

    UPDATE public.bills
    SET points_added = v_points_added, points_used = v_points_used
    WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false
  );
END;
$$;

-- ============================================================
-- FIX-02  cancel_bill — safe with split-payment bills
-- The old LEFT JOIN payments returned multiple rows for split
-- bills, crashing INTO v_bill with "query returned more than
-- one row". Fixed: lock bill alone, then query payments table
-- separately to derive cash total and credit flag.
-- ============================================================

CREATE OR REPLACE FUNCTION public.cancel_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
BEGIN
  -- Lock bill row only — no payments join
  SELECT * INTO v_bill
  FROM public.bills
  WHERE id = p_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044';
  END IF;

  -- Derive payment info from payments table (handles split safely)
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- 1. Mark cancelled
  UPDATE public.bills
  SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  -- 2. Restore stock
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    PERFORM public.adjust_stock(
      v_item.product_id, v_item.base_units,
      'adjustment', p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END LOOP;

  -- 3. Reverse credit portion
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'credit',
      v_credit_amount, v_new_bal,
      '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- 4. Roll back loyalty points
  IF v_bill.customer_id != 1 AND
     (v_bill.points_added > 0 OR v_bill.points_used > 0)
  THEN
    SELECT loyalty_points INTO v_curr_pts
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0,
      v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers
    SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',   v_bill.bill_number,
      'customer_id',   v_bill.customer_id,
      'total_amount',  v_bill.total_amount,
      'has_credit',    v_has_credit,
      'credit_amount', v_credit_amount,
      'points_added',  v_bill.points_added,
      'points_used',   v_bill.points_used
    )
  );

  RETURN jsonb_build_object(
    'id',          p_bill_id,
    'bill_number', v_bill.bill_number,
    'status',      'cancelled'
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) TO authenticated;

-- ============================================================
-- FIX-03  restore_bill — safe with split-payment bills
-- Same fix as cancel_bill: lock bill alone, query payments
-- separately. Also includes the FOR UPDATE OF p TOCTOU fix
-- from PATCH_v3_2 SEC-17.
-- ============================================================

CREATE OR REPLACE FUNCTION public.restore_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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
BEGIN
  -- Lock bill row only — no payments join
  SELECT * INTO v_bill
  FROM public.bills
  WHERE id = p_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status
      USING ERRCODE = 'P0045';
  END IF;

  -- Derive payment info safely
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- 1. Stock availability check with FOR UPDATE lock (TOCTOU fix)
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    -- Lock the product explicitly first
    SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;

    -- Then aggregate
    SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current_stock
    FROM public.stock_movements sm
    WHERE sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need % to restore',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- 2. Re-deduct stock
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    PERFORM public.adjust_stock(
      v_item.product_id, -v_item.base_units,
      'adjustment', p_bill_id, 'bill',
      'Restored bill ' || v_bill.bill_number, p_operator_id
    );
  END LOOP;

  -- 3. Re-apply credit
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'debit',
      v_credit_amount, v_new_bal,
      '[RESTORED] Bill ' || v_bill.bill_number, p_operator_id
    );
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- 4. Re-apply loyalty points
  IF v_bill.customer_id != 1 AND
     (v_bill.points_added > 0 OR v_bill.points_used > 0)
  THEN
    SELECT loyalty_points INTO v_curr_pts
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0,
      v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers
    SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Mark paid
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  -- 6. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',   v_bill.bill_number,
      'customer_id',   v_bill.customer_id,
      'total_amount',  v_bill.total_amount,
      'has_credit',    v_has_credit,
      'credit_amount', v_credit_amount
    )
  );

  RETURN jsonb_build_object(
    'id',          p_bill_id,
    'bill_number', v_bill.bill_number,
    'status',      'paid'
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;

-- ============================================================
-- FIX-04  return_bill — safe with split-payment bills
-- ============================================================

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_credit_share numeric;
BEGIN
  -- Lock bill row only
  SELECT * INTO v_bill
  FROM public.bills WHERE id = v_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046';
  END IF;

  -- Derive credit flag safely
  SELECT bool_or(method = 'credit')
  INTO   v_has_credit
  FROM   public.payments WHERE bill_id = v_bill_id;

  -- Calculate refund total
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;

  IF v_total_refund <= 0 THEN
    RAISE EXCEPTION 'INVALID_REFUND: total refund must be > 0'
      USING ERRCODE = 'P0047';
  END IF;

  -- 1. Return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (
    v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
    COALESCE(p_data->>'notes', 'Manual return'), v_operator_id
  )
  RETURNING id INTO v_return_id;

  -- 2. Return line items + restore stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(
      return_id, bill_item_id, product_id,
      qty_returned, base_units_returned, refund_amount
    ) VALUES (
      v_return_id,
      NULLIF(v_item->>'bill_item_id', '')::bigint,
      (v_item->>'product_id')::bigint,
      (v_item->>'qty_returned')::numeric,
      (v_item->>'base_units_returned')::numeric,
      (v_item->>'refund_amount')::numeric
    );
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
       (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number, v_operator_id
    );
  END LOOP;

  -- 3. Reverse credit proportion
  --    Pro-rate: credit_share = refund * (credit_paid / bill_total)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT COALESCE(SUM(CASE WHEN method='credit' THEN amount ELSE 0 END), 0)
    INTO   v_credit_share
    FROM   public.payments WHERE bill_id = v_bill_id;

    -- Scale credit refund proportionally to items returned
    v_credit_share := ROUND(
      v_total_refund * (v_credit_share / NULLIF(v_bill.total_amount, 0)), 2
    );

    IF v_credit_share > 0 THEN
      SELECT balance INTO v_curr_bal
      FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
      v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_share), 2);
      INSERT INTO public.credit_ledger(
        customer_id, bill_id, entry_type, amount,
        balance_after, notes, created_by
      ) VALUES (
        v_bill.customer_id, v_bill_id, 'credit',
        v_credit_share, v_new_bal,
        '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id
      );
      UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
    END IF;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number',  v_bill.bill_number,
      'return_id',    v_return_id,
      'total_refund', ROUND(v_total_refund, 2)
    )
  );

  RETURN jsonb_build_object(
    'return_id',    v_return_id,
    'bill_id',      v_bill_id,
    'total_refund', ROUND(v_total_refund, 2)
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;

-- ============================================================
-- FIX-05  reverse_purchase_order — atomic RPC
-- Replaces the multi-step JS reversePO() in Other.jsx.
-- Wraps stock removal, PO status update, supplier ledger
-- credit, and supplier balance update in one transaction.
-- ============================================================

CREATE OR REPLACE FUNCTION public.reverse_purchase_order(
  p_po_id       bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_po          record;
  v_item        record;
  v_ledger      record;
  v_total_owed  numeric := 0;
  v_curr_bal    numeric;
  v_new_bal     numeric;
BEGIN
  -- Lock PO
  SELECT po.*, s.balance AS supplier_balance
  INTO   v_po
  FROM   public.purchase_orders po
  JOIN   public.suppliers s ON s.id = po.supplier_id
  WHERE  po.id = p_po_id
  FOR UPDATE OF po;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PO_NOT_FOUND: id=%', p_po_id USING ERRCODE = 'P0090';
  END IF;
  IF v_po.status = 'cancelled' THEN
    RAISE EXCEPTION 'PO_ALREADY_CANCELLED' USING ERRCODE = 'P0093';
  END IF;
  IF v_po.status != 'received' THEN
    RAISE EXCEPTION 'PO_NOT_RECEIVED: can only reverse received POs, status=%',
      v_po.status USING ERRCODE = 'P0094';
  END IF;

  -- 1. Remove stock for each item
  FOR v_item IN
    SELECT poi.product_id, poi.qty_ordered, poi.sale_unit
    FROM public.purchase_order_items poi
    WHERE poi.po_id = p_po_id
  LOOP
    DECLARE
      v_bpq    numeric;
      v_base   numeric;
    BEGIN
      SELECT COALESCE(base_unit_qty, 1) INTO v_bpq
      FROM public.unit_conversions
      WHERE product_id = v_item.product_id AND sale_unit = v_item.sale_unit
      LIMIT 1;

      v_bpq  := COALESCE(v_bpq, 1);
      v_base := v_item.qty_ordered * v_bpq;

      PERFORM public.adjust_stock(
        v_item.product_id, -v_base,
        'adjustment', p_po_id, 'purchase_order',
        'Reversed PO ' || v_po.po_number, p_operator_id
      );
    END;
  END LOOP;

  -- 2. Mark PO cancelled
  UPDATE public.purchase_orders
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_po_id;

  -- 3. Reverse any supplier debit entries from this PO
  SELECT COALESCE(SUM(amount), 0) INTO v_total_owed
  FROM public.supplier_ledger
  WHERE po_id = p_po_id AND entry_type = 'debit';

  IF v_total_owed > 0 THEN
    SELECT balance INTO v_curr_bal
    FROM public.suppliers WHERE id = v_po.supplier_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_total_owed), 2);

    INSERT INTO public.supplier_ledger(
      supplier_id, po_id, entry_type, amount, balance_after, notes
    ) VALUES (
      v_po.supplier_id, p_po_id, 'credit',
      v_total_owed, v_new_bal,
      'Reversed PO ' || v_po.po_number
    );

    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'REVERSE_PO', 'purchase_order', p_po_id,
    jsonb_build_object(
      'po_number',   v_po.po_number,
      'supplier_id', v_po.supplier_id,
      'total_owed_reversed', v_total_owed
    )
  );

  RETURN jsonb_build_object(
    'po_id',            p_po_id,
    'po_number',        v_po.po_number,
    'status',           'cancelled',
    'owed_reversed',    v_total_owed
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.reverse_purchase_order(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.reverse_purchase_order(bigint, uuid) TO authenticated;

COMMIT;

-- Explicit grants for create_complete_bill (already set in PATCH_v3_1,
-- repeated here for clarity since this patch replaces the function body)
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
