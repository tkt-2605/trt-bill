-- ==============================================================================
-- TRT ShopOS PATCH v3.5 — Final QA Fixes (B-05, B-07, B-09)
-- B-05: create_complete_bill marks bills entirely 'unpaid' if credit exists (re-activates credit settlement)
-- B-07: update_complete_bill adjusts customers.balance and loyalty_points (delta drift fix)
-- B-09: RLS Hardening for bills, payments, stock_movements (SELECT-only for clients)
-- ==============================================================================

-- ============================================================
-- 1. B-05 create_complete_bill FIX
-- Changes Step 3 to conditionally set status = 'unpaid' if credit payment exists
-- ============================================================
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
  v_idempotency_key uuid  := NULLIF(p_data->>'idempotency_key', '')::uuid;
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

  -- Step 3: Insert bill header — B-05 FIX: status = 'unpaid' if credit
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status, subtotal, discount, total_amount, source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, 
    CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END, 
    v_subtotal, v_discount, v_total, 'pos', v_idempotency_key, v_operator_id
  )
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

  -- Step 6: Credit Ledger — FIX-04 B-04 logic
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
      -- B-01 Logic: Do not allow loyalty points on credit!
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


-- ============================================================
-- 2. B-07 update_complete_bill FIX
-- Handles edit deltas for credit, loyalty, and split payments.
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
  
  -- Old and New aggregates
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

  -- Guards
  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  
  -- Same-day restriction
  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;
  
  -- Gather old values
  v_old_pts_add  := v_bill.points_added;
  v_old_pts_used := v_bill.points_used;
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  -- Pre-flight payments array
  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    -- Fallback for backwards compat if someone bypasses Billing.jsx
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

  -- Step 1: Lock customer if adjustments needed
  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%', v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta USING ERRCODE = 'P0007';
    END IF;
  END IF;

  -- Step 2: Reverse old stock deductions
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(
      v_old_item.product_id,
      v_old_item.base_units,
      'adjustment',
      v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number,
      v_operator_id
    );
  END LOOP;

  -- Step 3: Remove old items & payments
  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

  -- Step 4: Validate + lock new stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;

    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO v_current, v_pname
    FROM public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE p.id = v_pid FOR UPDATE OF p;

    IF v_current < v_base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Step 5: Insert new items + deduct stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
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
      'sale',
      v_bill_id, 'bill',
      'Edit re-apply for bill ' || v_bill.bill_number,
      v_operator_id
    );
  END LOOP;

  -- Step 6: Insert new payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number) 
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Step 7: Apply deltas to customer balances
  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END, 
              ABS(v_credit_delta), 
              ROUND(v_curr_cust_bal + v_credit_delta, 2), 
              'Edit adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END, 
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END, 
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2), 
              'Edit redeem adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END, 
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END, 
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2), 
              'Edit earn adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
    END IF;
  END IF;

  -- Step 8: Update bill totals and status
  UPDATE public.bills
  SET
    status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
    subtotal     = v_subtotal,
    discount     = v_discount,
    total_amount = v_total,
    points_added = v_new_pts_add,
    points_used  = v_new_pts_used,
    updated_at   = now()
  WHERE id = v_bill_id;

  -- Step 9: Audit
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number', v_bill.bill_number,
      'new_total',   v_total,
      'new_subtotal', v_subtotal,
      'new_discount', v_discount,
      'credit_delta', v_credit_delta,
      'pts_earn_delta', v_pts_earn_delta
    )
  );

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$$;


-- ============================================================
-- 3. B-09 Hardening: RLS Missing Access Fix
-- Revokes open API access to financial ledger tables.
-- ============================================================

-- First, ensure tables have RLS enabled
ALTER TABLE public.bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

-- Drop insecure "FOR ALL" policies inserted by the initial schema script
DROP POLICY IF EXISTS "staff_all" ON public.bills;
DROP POLICY IF EXISTS "staff_all" ON public.bill_items;
DROP POLICY IF EXISTS "staff_all" ON public.payments;
DROP POLICY IF EXISTS "staff_all" ON public.stock_movements;

-- Restrict to SELECT ONLY.
-- Writes must occur through postgres functions which run with SECURITY DEFINER
DROP POLICY IF EXISTS "bills_read" ON public.bills;
CREATE POLICY "bills_read" ON public.bills FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "bill_items_read" ON public.bill_items;
CREATE POLICY "bill_items_read" ON public.bill_items FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "payments_read" ON public.payments;
CREATE POLICY "payments_read" ON public.payments FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "stock_movements_read" ON public.stock_movements;
CREATE POLICY "stock_movements_read" ON public.stock_movements FOR SELECT TO authenticated USING (true);

-- Ensure we can reload schema
-- SELECT pg_notify('pgrst', 'reload schema');
