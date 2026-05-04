-- ==============================================================================
-- TRT ShopOS PATCH v3.6 — Master QA Open Issue Fixes
-- N-02: update_complete_bill — add cancelled-bill guard
-- N-03: return_bill — pro-rate loyalty reversal (not all-or-nothing)
-- N-04: return_bill — double-return guard (qty cap)
-- N-05: restore_bill — restore credit bills to 'unpaid', not always 'paid'
-- N-06: clear_credit_bill — use credit_portion from payments, not total_amount
-- ==============================================================================


-- ============================================================
-- N-05 + N-06: restore_bill
-- The live version is from PATCH_v3_4. It hard-codes status='paid'
-- and does not account for split bills in the credit re-apply step.
-- Fix: use v_has_credit / v_credit_amount (already computed) to
--   a) set status = 'unpaid' when credit payments exist
--   b) re-apply only the credit portion, not total_amount
-- ============================================================
CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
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
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  -- Get credit portion from payments table (supports split bills)
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- Determine restored status based on payment composition
  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Stock check — TOCTOU-safe FOR UPDATE lock on product rows
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO   v_current_stock, v_pname
    FROM   public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE  p.id = v_item.product_id
    FOR UPDATE OF p;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only, not total_amount)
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

  -- Re-deduct stock
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
      p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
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

  -- Mark with correct status (N-05 fix: 'unpaid' for credit bills)
  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$$;


-- ============================================================
-- N-06: clear_credit_bill
-- The live version uses v_bill.total_amount (the full bill total)
-- to reduce the customer balance. For split bills (e.g. ₹400 cash
-- + ₹600 credit = ₹1000 total) this over-reduces by ₹400.
-- Fix: query the credit portion from payments WHERE method='credit'.
-- ============================================================
CREATE OR REPLACE FUNCTION public.clear_credit_bill(
  p_bill_id      bigint,
  p_pay_type     text,
  p_reference    text DEFAULT NULL,
  p_operator_id  uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill           record;
  v_cust           record;
  v_credit_portion numeric;
  v_new_bal        numeric;
BEGIN
  -- Lock bill
  SELECT b.*, c.balance AS cust_balance, c.name AS cust_name
  INTO   v_bill
  FROM   public.bills b
  JOIN   public.customers c ON c.id = b.customer_id
  WHERE  b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'paid' THEN RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048'; END IF;
  IF v_bill.customer_id = 1 THEN RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049'; END IF;

  -- N-06 FIX: Get actual credit portion from payments table
  SELECT COALESCE(SUM(amount), 0)
  INTO   v_credit_portion
  FROM   public.payments
  WHERE  bill_id = p_bill_id AND method = 'credit';

  IF v_credit_portion <= 0 THEN
    RAISE EXCEPTION 'NO_CREDIT_PAYMENTS: bill has no credit payment rows' USING ERRCODE = 'P0049';
  END IF;

  -- Lock customer for balance update
  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

  -- Reduce balance by credit portion only (not total_amount)
  v_new_bal := ROUND(GREATEST(0, v_cust.balance - v_credit_portion), 2);

  INSERT INTO public.credit_ledger(
    customer_id, bill_id, entry_type, amount,
    balance_after, notes, created_by, reference_number
  ) VALUES (
    v_bill.customer_id, p_bill_id, 'credit',
    v_credit_portion, v_new_bal,
    'Paid Bill ' || v_bill.bill_number || ' via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END,
    p_operator_id, p_reference
  );

  UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CLEAR_CREDIT_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',    v_bill.bill_number,
      'credit_portion', v_credit_portion,
      'total_amount',   v_bill.total_amount,
      'pay_type',       p_pay_type,
      'customer_id',    v_bill.customer_id
    ));

  RETURN jsonb_build_object('bill_id', p_bill_id, 'new_balance', v_new_bal, 'status', 'paid');
END;
$$;


-- ============================================================
-- N-02: update_complete_bill — add cancelled-bill guard
-- The v3.1 guard was: IF status != 'paid' THEN RAISE.
-- v3.5 removed it entirely to allow 'unpaid' edits.
-- We restore only the 'cancelled' check; 'unpaid' must remain editable.
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill          record;
  v_operator_id   uuid;
  v_total         numeric;
  v_subtotal      numeric;
  v_discount      numeric;
  v_loyalty_mode  text;
  v_items_arr     jsonb;
  v_payments_arr  jsonb;
  v_item          jsonb;
  v_old_item      record;
  v_payment       jsonb;

  v_old_credit    numeric := 0;
  v_new_credit    numeric := 0;
  v_credit_delta  numeric := 0;
  v_old_pts_add   numeric := 0;
  v_new_pts_add   numeric := 0;
  v_old_pts_used  numeric := 0;
  v_new_pts_used  numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid           bigint;
  v_base_units    numeric;
  v_current       numeric;
  v_pname         text;
  v_promo         record;
  v_curr_cust_bal numeric := 0;
  v_curr_cust_pts numeric := 0;
  v_cust_limit    numeric;
  v_cust_enforce  text;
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

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;

  -- N-02 FIX: block cancelled bills; 'unpaid' bills remain editable
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: cancelled bills cannot be edited — use restore_bill first'
      USING ERRCODE = 'P0042';
  END IF;

  -- Same-day only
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

  -- Reverse old stock
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

  -- Validate new stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;
    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO v_current, v_pname
    FROM public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE p.id = v_pid FOR UPDATE OF p;
    IF v_current < v_base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Insert new items + deduct stock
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

  -- Insert new payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric,
            NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Apply customer balance/points deltas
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
    jsonb_build_object('bill_number', v_bill.bill_number, 'new_total', v_total,
                       'credit_delta', v_credit_delta, 'pts_earn_delta', v_pts_earn_delta));

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$$;


-- ============================================================
-- N-03 + N-04: return_bill
-- N-03: pro-rate loyalty reversal by refund proportion
-- N-04: guard against returning more than originally sold per item
-- This is a full replacement of the v3.4 version.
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
  -- N-04: double-return guard variables
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit') INTO v_has_credit FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  -- N-04 FIX: Pre-flight check — verify no item exceeds remaining returnable qty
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

  -- Insert return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  -- Insert return items + restore stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- N-03 FIX: Pro-rate loyalty reversal by (refund / bill_total)
  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  -- STORE CREDIT FOR RETURNS (Applies anytime a registered customer returns)
  -- Instead of just reversing credit if unpaid, this gives true store credit 
  -- allowing `balance` to go negative.
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- Subtract refund from balance (if balance is 0, it becomes negative, meaning store owes customer)
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$$;


-- ============================================================
-- Grants
-- ============================================================
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;


-- ============================================================
-- D-04: v_daily_sales — deduct bill_returns from total_revenue
-- ============================================================
CREATE OR REPLACE VIEW public.v_daily_sales AS
SELECT
  b.bill_date,
  COUNT(*) FILTER (WHERE b.status = 'paid')               AS bill_count,
  COALESCE(SUM(b.total_amount) FILTER (WHERE b.status = 'paid'), 0)
    - COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
                JOIN public.bills b2 ON b2.id = br.bill_id 
                WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0)
                                                           AS total_revenue,
  ROUND(AVG(b.total_amount) FILTER (WHERE b.status='paid'), 2) AS avg_bill,
  SUM(p.amount) FILTER (WHERE p.method = 'cash')          AS cash,
  SUM(p.amount) FILTER (WHERE p.method = 'upi')           AS upi,
  SUM(p.amount) FILTER (WHERE p.method = 'credit')        AS credit,
  SUM(p.amount) FILTER (WHERE p.method IN ('card','bank')) AS card,
  COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
            JOIN public.bills b2 ON b2.id = br.bill_id 
            WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0) AS total_returns
FROM public.bills b
LEFT JOIN public.payments p ON p.bill_id = b.id
WHERE b.status != 'cancelled'
GROUP BY b.bill_date
ORDER BY b.bill_date DESC;

-- ============================================================
-- DB Consistency Fixes for v3.4/v3.6 New Entry Types
-- ============================================================
ALTER TABLE public.loyalty_ledger 
  DROP CONSTRAINT IF EXISTS loyalty_ledger_entry_type_check;

ALTER TABLE public.loyalty_ledger 
  ADD CONSTRAINT loyalty_ledger_entry_type_check 
  CHECK (entry_type IN ('earn','redeem','expire','adjust','cancel_reversal','restore_regrant','return_penalty','cancel','refund'));

DO $$ BEGIN
  ALTER TABLE public.credit_ledger ADD COLUMN reference_number TEXT;
EXCEPTION WHEN duplicate_column THEN NULL;
END $$;

-- ============================================================
-- D-05: update_product_atomic — wrap all 4 edit steps in one
--       server-side transaction (atomicity fix)
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_id       bigint := (p_data->>'id')::bigint;
  v_conv     jsonb;
  v_tier     jsonb;
  v_caller   text;
BEGIN
  -- Admin or stock_manager only
  SELECT role INTO v_caller FROM public.profiles
  WHERE id = auth.uid() AND is_active = true;
  IF v_caller NOT IN ('admin','stock_manager') THEN
    RAISE EXCEPTION 'FORBIDDEN: admin or stock_manager required' USING ERRCODE = '42501';
  END IF;

  IF v_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_PRODUCT_ID' USING ERRCODE = 'P0060';
  END IF;

  -- Step 1: Core fields
  UPDATE public.products SET
    name                = p_data->>'name',
    brand               = NULLIF(p_data->>'brand',''),
    barcode             = NULLIF(p_data->>'barcode',''),
    hsn_code            = NULLIF(p_data->>'hsn_code',''),
    base_price          = (p_data->>'base_price')::numeric,
    cost_price          = NULLIF(p_data->>'cost_price','')::numeric,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, false),
    updated_by          = auth.uid(),
    updated_at          = now()
  WHERE id = v_id;

  -- Step 2: Reorder level (stock_reorder_levels upsert)
  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels(product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE
      SET reorder_level = EXCLUDED.reorder_level;
  END IF;

  -- Step 3: Unit conversions — replace all
  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions','[]'::jsonb)) LOOP
    IF (v_conv->>'sale_unit') IS NOT NULL AND (v_conv->>'base_unit_qty')::numeric > 0 THEN
      INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty)
      VALUES (v_id, trim(v_conv->>'sale_unit'), (v_conv->>'base_unit_qty')::numeric);
    END IF;
  END LOOP;

  -- Step 4: Price tiers — replace all
  DELETE FROM public.product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers','[]'::jsonb)) LOOP
    IF (v_tier->>'label') IS NOT NULL
       AND (v_tier->>'min_base_qty')::numeric > 0
       AND (v_tier->>'price_per_base_unit')::numeric > 0 THEN
      INSERT INTO public.product_price_tiers(product_id, label, min_base_qty, price_per_base_unit)
      VALUES (v_id, trim(v_tier->>'label'),
              (v_tier->>'min_base_qty')::numeric,
              (v_tier->>'price_per_base_unit')::numeric);
    END IF;
  END LOOP;

  RETURN jsonb_build_object('id', v_id, 'ok', true);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.update_product_atomic(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_product_atomic(jsonb) TO authenticated;

-- ============================================================
-- D-03: create_complete_bill — honour replaces_bill_id
--       Cancel the prior bill if it is from CURRENT_DATE and
--       not already cancelled. Silent no-op for past-day bills.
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
  v_method          text;
  v_operator_id     uuid;
  v_idempotency_key uuid;
  v_item            jsonb;
  v_loyalty_mode    text;
  v_points_used     numeric;
  v_promo           record;
  v_points_added    numeric := 0;
  v_cust_balance    numeric;
  v_new_balance     numeric;
  v_existing        record;
  -- D-03
  v_replaces_id     bigint;
  v_old_bill        record;
  -- payments (split)
  v_pay_item        jsonb;
  v_pay_total       numeric := 0;
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_bill_status     text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_method          := p_data->>'pay_method';
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key','')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode','none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);
  v_replaces_id     := NULLIF(p_data->>'replaces_bill_id','')::bigint;

  -- ── Idempotency check ──────────────────────────────────────
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true
      );
    END IF;
  END IF;

  -- ── Validation ────────────────────────────────────────────
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE = 'P0008';
  END IF;

  -- ── D-03: cancel prior bill if same-day and not already cancelled ──
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO v_old_bill
    FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      -- Restore stock for old bill items
      FOR v_item IN SELECT * FROM jsonb_array_elements(
        (SELECT jsonb_agg(jsonb_build_object(
          'product_id', bi.product_id,
          'base_units', bi.base_units,
          'bill_id', bi.bill_id
        ))
        FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id)
      ) LOOP
        PERFORM public.adjust_stock(
          (v_item->>'product_id')::bigint,
          (v_item->>'base_units')::numeric,  -- positive = restore
          'cancel_restore',
          v_replaces_id, 'bill',
          'Auto-cancelled — replaced by redraft',
          v_operator_id
        );
      END LOOP;

      -- Reverse credit balance if old bill was credit/unpaid
      IF v_old_bill.status = 'unpaid' THEN
        DECLARE
          v_old_credit numeric;
          v_bal_after_credit numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit
          FROM public.payments
          WHERE bill_id = v_replaces_id AND method = 'credit';

          IF v_old_credit > 0 THEN
            -- Capture new balance BEFORE reading again in INSERT
            UPDATE public.customers
            SET balance = GREATEST(0, balance - v_old_credit)
            WHERE id = v_old_bill.customer_id
            RETURNING balance INTO v_bal_after_credit;

            INSERT INTO public.credit_ledger(
              customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
            ) VALUES (
              v_old_bill.customer_id, v_replaces_id, 'credit', v_old_credit,
              v_bal_after_credit,
              'Auto-cancelled by redraft', v_operator_id
            );
          END IF;
        END;
      END IF;

      -- Reverse loyalty points
      IF v_old_bill.customer_id != 1 THEN
        DECLARE
          v_net_pts numeric := COALESCE(v_old_bill.points_added,0) - COALESCE(v_old_bill.points_used,0);
          v_pts_after numeric;
        BEGIN
          IF v_net_pts != 0 THEN
            -- Capture new points balance BEFORE reading again in INSERT
            UPDATE public.customers
            SET loyalty_points = GREATEST(0, loyalty_points - v_net_pts)
            WHERE id = v_old_bill.customer_id
            RETURNING loyalty_points INTO v_pts_after;

            INSERT INTO public.loyalty_ledger(
              customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
            ) VALUES (
              v_old_bill.customer_id, v_replaces_id, 'cancel_reversal', -v_net_pts,
              v_pts_after,
              'Auto-cancelled by redraft', v_operator_id
            );
          END IF;
        END;
      END IF;

      UPDATE public.bills SET status = 'cancelled' WHERE id = v_replaces_id;
    END IF;
  END IF;

  -- ── Step 1: Stock pre-flight lock ─────────────────────────
  -- FIX: FOR UPDATE cannot be used with aggregate functions.
  -- Lock the product row first, then aggregate stock separately.
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      -- Step 1a: Lock the row (no aggregates)
      SELECT name INTO v_pname FROM public.products WHERE id = v_pid FOR UPDATE;
      -- Step 1b: Aggregate stock movements separately
      SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
      FROM public.stock_movements WHERE product_id = v_pid;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
          v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- ── Step 2: Bill number ───────────────────────────────────
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- ── Step 3: Determine status (split-payment credit check) ─
  v_bill_status := 'paid';
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      IF (v_pay_item->>'method') = 'credit' THEN
        v_has_credit   := true;
        v_credit_amount := v_credit_amount + COALESCE((v_pay_item->>'amount')::numeric, 0);
      END IF;
    END LOOP;
    IF v_has_credit THEN v_bill_status := 'unpaid'; END IF;
  ELSIF v_method = 'credit' THEN
    v_has_credit    := true;
    v_credit_amount := v_total;
    v_bill_status   := 'unpaid';
  END IF;

  -- ── Step 4: Insert bill ───────────────────────────────────
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status,
    subtotal, discount, total_amount,
    source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, v_bill_status,
    v_subtotal, v_discount, v_total,
    'pos', v_idempotency_key, v_operator_id
  )
  RETURNING id INTO v_bill_id;

  -- ── Step 5: Items + stock ─────────────────────────────────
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
      NULLIF(v_item->>'tier_id','')::bigint,
      NULLIF(v_item->>'tier_label',''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill',
      'Bill ' || v_bill_number, v_operator_id
    );
  END LOOP;

  -- ── Step 6: Payments ──────────────────────────────────────
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      INSERT INTO public.payments(bill_id, method, amount, reference_number)
      VALUES (
        v_bill_id,
        v_pay_item->>'method',
        (v_pay_item->>'amount')::numeric,
        NULLIF(v_pay_item->>'reference_number','')
      );
    END LOOP;
  ELSE
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_method, v_total, NULLIF(p_data->>'reference_number',''));
  END IF;

  -- ── Step 7: Credit ledger ─────────────────────────────────
  IF v_has_credit AND v_cust_id != 1 THEN
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
    SELECT balance, credit_limit, credit_enforcement INTO v_cust_balance
    FROM public.customers WHERE id = v_cust_id; -- re-read after lock

    DECLARE
      v_limit       numeric;
      v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_cust_id;
      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: limit=%, would_be=%',
          v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_cust_id, v_bill_id, 'debit', v_credit_amount,
      ROUND(v_cust_balance + v_credit_amount, 2), 'Bill ' || v_bill_number, v_operator_id
    );
    UPDATE public.customers
    SET balance = ROUND(v_cust_balance + v_credit_amount, 2)
    WHERE id = v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- ── Step 8: Loyalty ───────────────────────────────────────
  SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;

  IF v_cust_id != 1 AND v_promo.is_active THEN
    -- B-01: No loyalty on credit-only bills
    IF v_loyalty_mode = 'earn' AND v_has_credit AND v_credit_amount >= v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE = 'P0050';
    END IF;

    -- Redeem
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        IF v_curr_pts < v_points_used THEN
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE = 'P0007';
        END IF;
        UPDATE public.customers
        SET loyalty_points = ROUND(loyalty_points - v_points_used, 2)
        WHERE id = v_cust_id;
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
        )
        SELECT v_cust_id, v_bill_id, 'redeem', -v_points_used,
               ROUND(loyalty_points, 2),
               'Redeemed — Bill ' || v_bill_number, v_operator_id
        FROM public.customers WHERE id = v_cust_id;

        UPDATE public.bills SET points_used = v_points_used WHERE id = v_bill_id;
      END;
    END IF;

    -- Earn
    IF v_loyalty_mode = 'earn' THEN
      DECLARE
        v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        IF (v_monthly_spent + v_total) >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET loyalty_points       = ROUND(loyalty_points + v_points_added, 2),
                loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE id = v_cust_id;

            INSERT INTO public.loyalty_ledger(
              customer_id, bill_id, entry_type, points_change, balance_after, notes, expires_at, created_by
            )
            SELECT v_cust_id, v_bill_id, 'earn', v_points_added,
                   ROUND(loyalty_points, 2),
                   'Earned — Bill ' || v_bill_number,
                   NOW() + (v_promo.points_expiry_days || ' days')::interval,
                   v_operator_id
            FROM public.customers WHERE id = v_cust_id;

            UPDATE public.bills SET points_added = v_points_added WHERE id = v_bill_id;
          END IF;
        END IF;
      END;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'id',          v_bill_id,
    'bill_number', v_bill_number,
    'status',      v_bill_status,
    'replaced',    (v_replaces_id IS NOT NULL)
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
