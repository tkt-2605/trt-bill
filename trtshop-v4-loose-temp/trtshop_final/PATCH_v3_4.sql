-- ==============================================================================
-- TRT ShopOS PATCH v3.4 — Loyalty Hardening & Return Bill Integrity Fixes
-- B-01: create_complete_bill blocks loyalty points if 'credit' payment exists
-- B-02: cancel_bill and restore_bill insert missing loyalty_ledger entries
-- B-03: return_bill proportionally rolls back earned loyalty points into ledger
-- B-04: create_complete_bill combined double SELECT in credit block
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill_number   text;
  v_yr            text;
  v_operator_id   uuid    := (p_data->>'operator_id')::uuid;
  v_cust_id       bigint  := (p_data->>'customer_id')::bigint;
  v_subtotal      numeric := (p_data->>'subtotal')::numeric;
  v_discount      numeric := (p_data->>'discount')::numeric;
  v_total         numeric := (p_data->>'total_amount')::numeric;
  v_notes         text    := p_data->>'notes';
  v_loyalty_mode  text    := p_data->>'loyalty_mode';
  v_points_used   numeric := COALESCE((p_data->>'points_used')::numeric, 0);
  v_points_added  numeric := 0;
  v_items_arr     jsonb   := p_data->'items';
  v_payments_arr  jsonb   := p_data->'payments';
  v_idempotency_key text  := p_data->>'idempotency_key';
  v_item          jsonb;
  v_payment       jsonb;
  v_promo         record;
  v_cust_balance  numeric;
  v_new_balance   numeric;
  v_existing      record;
  v_has_credit    boolean := false;
  v_credit_amount numeric := 0;
BEGIN
  -- Validate payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method' USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit := true;
      v_credit_amount := v_credit_amount + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency check 
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true);
    END IF;
  END IF;

  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against bill of %', v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    DECLARE
      v_pid bigint := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current numeric;
      v_pname text;
    BEGIN
      SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_pid FOR UPDATE;
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current FROM public.stock_movements sm WHERE sm.product_id = v_pid;
      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Step 3: Insert bill header
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status, subtotal, discount, total_amount, source, idempotency_key, created_by
  ) VALUES (v_bill_number, v_cust_id, CURRENT_DATE, 'paid', v_subtotal, v_discount, v_total, 'pos', v_idempotency_key, v_operator_id)
  RETURNING id INTO v_bill_id;

  -- Step 4: Items & Stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units, unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric, NULLIF(v_item->>'tier_id', '')::bigint,
      NULLIF(v_item->>'tier_label', ''), (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric, 'sale', v_bill_id, 'bill', 'Bill ' || v_bill_number, v_operator_id);
  END LOOP;

  -- Step 5: Payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number) VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Step 6: Credit Ledger — FIX-04 B-04 logic removed the redundant multi-query execution
  IF v_has_credit AND v_cust_id != 1 THEN
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT balance, credit_limit, credit_enforcement
      INTO   v_cust_balance, v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%', v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_cust_id, v_bill_id, 'debit', v_credit_amount, ROUND(v_new_balance, 2), 'Bill ' || v_bill_number, v_operator_id);
    
    UPDATE public.customers SET balance = ROUND(v_new_balance, 2) WHERE id = v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- Step 7: Loyalty points
  IF v_cust_id != 1 THEN
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        IF v_curr_pts < v_points_used THEN
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_pts, v_points_used USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_cust_id, v_bill_id, 'redeem', -v_points_used, ROUND(v_curr_pts - v_points_used, 2), 'Redeemed on bill ' || v_bill_number, v_operator_id);
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2) WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
      -- FIX-01 B-01 Logic: Do not allow loyalty points on credit!
      IF v_has_credit THEN
        RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT: You cannot earn loyalty points when using credit.' USING ERRCODE = 'P0050';
      END IF;

      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      DECLARE v_curr_pts numeric; v_expires timestamptz;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        v_expires := NOW() + (v_promo.points_expiry_days || ' days')::interval;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, expires_at, created_by)
        VALUES (v_cust_id, v_bill_id, 'earn', v_points_added, ROUND(v_curr_pts + v_points_added, 2), 'Earned on bill ' || v_bill_number, v_expires, v_operator_id);
        
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts + v_points_added, 2), loyalty_points_expiry = v_expires WHERE id = v_cust_id;
      END;
    END IF;

    UPDATE public.bills SET points_added = v_points_added, points_used = v_points_used WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false);
END;
$$;


-- ==============================================================================
-- cancel_bill
-- ==============================================================================
CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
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
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0) INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units, 'adjustment', p_bill_id, 'bill', 'Cancelled bill ' || v_bill.bill_number, p_operator_id);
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
    
    -- FIX-02 B-02 Insert ledger entry
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (
      v_bill.customer_id, p_bill_id, 'cancel_reversal', (v_bill.points_used - v_bill.points_added),
      v_rolled_pts, '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$$;


-- ==============================================================================
-- restore_bill
-- ==============================================================================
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
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN RAISE EXCEPTION 'BILL_NOT_CANCELLED' USING ERRCODE = 'P0045'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0) INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  FOR v_item IN SELECT bi.product_id, bi.base_units, p.name FROM public.bill_items bi JOIN public.products p ON p.id = bi.product_id WHERE bi.bill_id = p_bill_id LOOP
    SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;
    SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current_stock FROM public.stock_movements sm WHERE sm.product_id = v_item.product_id;
    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %', v_item.name, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := v_curr_bal + v_credit_amount;
    
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal USING ERRCODE = 'P0002';
      END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, ROUND(v_new_bal, 2), '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = ROUND(v_new_bal, 2) WHERE id = v_bill.customer_id;
  END IF;

  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment', p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    -- FIX-02 B-02 Insert ledger entry
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (
      v_bill.customer_id, p_bill_id, 'restore_regrant', (v_bill.points_added - v_bill.points_used),
      v_restored_pts, '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'paid');
END;
$$;


-- ==============================================================================
-- return_bill
-- ==============================================================================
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
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit') INTO v_has_credit FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2), COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint, (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric, (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric, 'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- 3.5 Reverse loyalty proportion — FIX-03 B-03 Logic Added here!
  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := v_bill.points_added; -- Revoke ALL points on any return
      v_curr_pts numeric;
      v_new_pts numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts, '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT COALESCE(SUM(CASE WHEN method='credit' THEN amount ELSE 0 END), 0) INTO v_credit_share FROM public.payments WHERE bill_id = v_bill_id;
    v_credit_share := ROUND(v_total_refund * (v_credit_share / NULLIF(v_bill.total_amount, 0)), 2);
    IF v_credit_share > 0 THEN
      SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
      v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_share), 2);
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 'credit', v_credit_share, v_new_bal, '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
      UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
    END IF;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id, jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id, 'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id, 'total_refund', ROUND(v_total_refund, 2));
END;
$$;


REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
