-- ============================================================
-- TRT ShopOS — Part 4B: Bill Lifecycle Functions
-- ============================================================

-- ── cancel_bill ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill record; v_item record; v_has_credit boolean; v_credit_amount numeric;
  v_curr_bal numeric; v_new_bal numeric; v_curr_pts numeric; v_rolled_pts numeric; v_has_returns boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;
  SELECT EXISTS(SELECT 1 FROM public.bill_returns WHERE bill_id = p_bill_id) INTO v_has_returns;
  IF v_has_returns THEN RAISE EXCEPTION 'BILL_HAS_RETURNS' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units, 'return_in', p_bill_id, 'bill', 'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal, '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'cancel_reversal', (v_bill.points_used - v_bill.points_added), v_rolled_pts, '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));
  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END; $$;

-- ── restore_bill ────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill record; v_item record; v_has_credit boolean; v_credit_amount numeric;
  v_curr_bal numeric; v_new_bal numeric; v_curr_pts numeric; v_restored_pts numeric;
  v_current_stock numeric; v_pname text; v_new_status text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN RAISE EXCEPTION 'BILL_NOT_CANCELLED' USING ERRCODE = 'P0045'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;
  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Stock check
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    SELECT name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;
    SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current_stock FROM public.stock_movements sm WHERE sm.product_id = v_item.product_id;
    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %', v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE' USING ERRCODE = 'P0002'; END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal, '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- Re-deduct stock
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'sale', p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id, false);
  END LOOP;

  -- Re-apply loyalty
  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant', (v_bill.points_added - v_bill.points_used), v_restored_pts, '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));
  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END; $$;

-- ── return_bill ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id bigint := (p_data->>'bill_id')::bigint; v_operator_id uuid := (p_data->>'operator_id')::uuid;
  v_bill record; v_item jsonb; v_has_credit boolean; v_total_refund numeric := 0;
  v_total_cgst_rev numeric := 0; v_total_sgst_rev numeric := 0; v_return_id bigint;
  v_curr_bal numeric; v_new_bal numeric; v_already_returned numeric; v_original_qty numeric;
  v_new_return_qty numeric; v_credit_amt numeric := 0; v_refund_ratio numeric;
  v_src_qty numeric; v_src_cgst numeric; v_src_sgst numeric;
  v_line_cgst_rev numeric; v_line_sgst_rev numeric; v_line_ratio numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0) INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;
    SELECT COALESCE(SUM(bri.qty_returned), 0) INTO v_already_returned FROM public.bill_return_items bri WHERE bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;
    SELECT qty INTO v_original_qty FROM public.bill_items WHERE id = NULLIF(v_item->>'bill_item_id', '')::bigint;
    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD' USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2), COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;
    SELECT qty, cgst_amount, sgst_amount INTO v_src_qty, v_src_cgst, v_src_sgst FROM public.bill_items WHERE id = NULLIF(v_item->>'bill_item_id', '')::bigint;
    v_line_ratio := CASE WHEN v_src_qty > 0 THEN v_new_return_qty / v_src_qty ELSE 0 END;
    v_line_cgst_rev := ROUND(COALESCE(v_src_cgst, 0) * v_line_ratio, 2);
    v_line_sgst_rev := ROUND(COALESCE(v_src_sgst, 0) * v_line_ratio, 2);
    v_total_cgst_rev := v_total_cgst_rev + v_line_cgst_rev;
    v_total_sgst_rev := v_total_sgst_rev + v_line_sgst_rev;

    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount, cgst_amount, sgst_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint, (v_item->>'product_id')::bigint, v_new_return_qty,
      (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric, v_line_cgst_rev, v_line_sgst_rev);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- Loyalty proportional reversal
  IF v_bill.customer_id != 1 AND v_bill.total_amount > 0 THEN
    v_refund_ratio := v_total_refund / v_bill.total_amount;
    IF v_bill.points_added > 0 THEN
      DECLARE v_earned_share numeric := ROUND(v_bill.points_added * v_refund_ratio, 2); v_curr_pts numeric; v_new_pts numeric;
      BEGIN
        IF v_earned_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := GREATEST(0, v_curr_pts - v_earned_share);
          UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_earned_share, v_new_pts, '[RETURN] earn clawback ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_added = GREATEST(0, points_added - v_earned_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;
    IF v_bill.points_used > 0 THEN
      DECLARE v_used_share numeric := ROUND(v_bill.points_used * v_refund_ratio, 2); v_curr_pts numeric; v_new_pts numeric;
      BEGIN
        IF v_used_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := ROUND(v_curr_pts + v_used_share, 2);
          UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_refund', v_used_share, v_new_pts, '[RETURN] redeemed pts returned ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_used = GREATEST(0, points_used - v_used_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;
  END IF;

  -- Store-credit refund for registered customers
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal, '[RETURN] Store Credit Refund ' || v_bill.bill_number, v_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id, 'total_refund', ROUND(v_total_refund, 2),
      'cgst_reversed', ROUND(v_total_cgst_rev, 2), 'sgst_reversed', ROUND(v_total_sgst_rev, 2)));
  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id, 'total_refund', ROUND(v_total_refund, 2),
    'cgst_reversed', ROUND(v_total_cgst_rev, 2), 'sgst_reversed', ROUND(v_total_sgst_rev, 2));
END; $$;

-- ── clear_credit_bill ───────────────────────────────────────
CREATE OR REPLACE FUNCTION public.clear_credit_bill(p_bill_id bigint, p_pay_type text, p_reference text DEFAULT NULL, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_bill record; v_cust record; v_credit_portion numeric; v_new_bal numeric;
BEGIN
  SELECT b.*, c.balance AS cust_balance FROM public.bills b JOIN public.customers c ON c.id = b.customer_id
  WHERE b.id = p_bill_id FOR UPDATE OF b INTO v_bill;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'paid' THEN RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048'; END IF;
  IF v_bill.customer_id = 1 THEN RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049'; END IF;
  SELECT COALESCE(SUM(amount), 0) INTO v_credit_portion FROM public.payments WHERE bill_id = p_bill_id AND method = 'credit';
  IF v_credit_portion <= 0 THEN RAISE EXCEPTION 'NO_CREDIT_PAYMENTS' USING ERRCODE = 'P0049'; END IF;
  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
  v_new_bal := ROUND(v_cust.balance - v_credit_portion, 2);
  INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by, reference_number)
  VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_portion, v_new_bal,
    'Paid Bill ' || v_bill.bill_number || ' via ' || upper(p_pay_type) || CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END,
    p_operator_id, p_reference);
  UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CLEAR_CREDIT_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number, 'credit_portion', v_credit_portion));
  RETURN jsonb_build_object('bill_id', p_bill_id, 'new_balance', v_new_bal, 'status', 'paid');
END; $$;
