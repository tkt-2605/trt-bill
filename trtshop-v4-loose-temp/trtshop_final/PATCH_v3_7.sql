-- ==============================================================================
-- TRT ShopOS PATCH v3.7 — Loose Item (Variable-Price Barcode) Support
--
-- WHAT LOOSE MEANS:
--   Items sold by weight/amount where the price is encoded in the barcode.
--   Barcode format: L<price>  e.g. L120 = ₹120, L12.50 = ₹12.50
--   The cashier scans the printed label from the weighing scale.
--
-- DESIGN:
--   • One real "Loose Item" product in the DB (is_stockable = false).
--     No phantom products. Bill history, reports, returns all work normally.
--   • No stock is tracked — you cannot track grams of loose goods.
--   • The price comes entirely from the barcode, not from products.base_price.
--   • No RPC changes needed — create_complete_bill already accepts
--     items with arbitrary unit_price.
-- ==============================================================================

-- ── 1. Add is_stockable column to products ────────────────────────────────────
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS is_stockable BOOLEAN NOT NULL DEFAULT true;

COMMENT ON COLUMN public.products.is_stockable IS
  'false = no stock check or stock movement on sale/cancel/restore. '
  'Used for loose/variable-weight items priced by barcode.';

-- ── 2. Add loose_product_id to promo_settings ────────────────────────────────
ALTER TABLE public.promo_settings
  ADD COLUMN IF NOT EXISTS loose_product_id BIGINT
    REFERENCES public.products(id) ON DELETE SET NULL;

COMMENT ON COLUMN public.promo_settings.loose_product_id IS
  'The product used for all loose/variable-price barcode scans. '
  'Barcode L120 → this product at unit_price=120. NULL = feature disabled.';

-- ── 3. Create the Loose Item product ─────────────────────────────────────────
INSERT INTO public.products (name, base_unit, base_price, is_active, is_stockable, discount_ineligible)
VALUES ('Loose Item', 'unit', 0, true, false, true)
ON CONFLICT DO NOTHING;

-- ── 4. Wire it into promo_settings ───────────────────────────────────────────
UPDATE public.promo_settings
SET    loose_product_id = (
         SELECT id FROM public.products
         WHERE  name = 'Loose Item' AND is_stockable = false
         LIMIT  1
       )
WHERE  id = 1
  AND  loose_product_id IS NULL;

-- ── 5. Update create_complete_bill to skip stock for non-stockable items ──────
-- All other logic (payments, credit, loyalty, ledger entries) unchanged.
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id         bigint;
  v_bill_number     text;
  v_yr              text;
  v_operator_id     uuid    := (p_data->>'operator_id')::uuid;
  v_cust_id         bigint  := (p_data->>'customer_id')::bigint;
  v_subtotal        numeric := (p_data->>'subtotal')::numeric;
  v_discount        numeric := (p_data->>'discount')::numeric;
  v_total           numeric := (p_data->>'total_amount')::numeric;
  v_loyalty_mode    text    := p_data->>'loyalty_mode';
  v_points_used     numeric := COALESCE((p_data->>'points_used')::numeric, 0);
  v_points_added    numeric := 0;
  v_items_arr       jsonb   := p_data->'items';
  v_payments_arr    jsonb   := p_data->'payments';
  v_idempotency_key uuid    := NULLIF(p_data->>'idempotency_key','')::uuid;
  v_item            jsonb;
  v_payment         jsonb;
  v_promo           record;
  v_cust_balance    numeric;
  v_new_balance     numeric;
  v_existing        record;
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_bill_status     text;
  v_replaces_id     bigint  := NULLIF(p_data->>'replaces_bill_id','')::bigint;
  v_old_bill        record;
  v_is_stockable    boolean;
BEGIN
  -- Validate payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method' USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit    := true;
      v_credit_amount := v_credit_amount + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM   public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing.id,
        'bill_number', v_existing.bill_number, 'idempotent', true);
    END IF;
  END IF;

  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012'; END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE = 'P0008'; END IF;

  -- D-03: auto-cancel prior same-day bill if redrafting
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO   v_old_bill FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      FOR v_item IN SELECT * FROM jsonb_array_elements(
          (SELECT jsonb_agg(jsonb_build_object('product_id', bi.product_id, 'base_units', bi.base_units))
           FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id))
      LOOP
        SELECT COALESCE(is_stockable, true) INTO v_is_stockable
        FROM public.products WHERE id = (v_item->>'product_id')::bigint;
        IF v_is_stockable THEN
          PERFORM public.adjust_stock(
            (v_item->>'product_id')::bigint, (v_item->>'base_units')::numeric,
            'cancel_restore', v_replaces_id, 'bill',
            'Auto-cancelled — replaced by redraft', v_operator_id);
        END IF;
      END LOOP;

      IF v_old_bill.status = 'unpaid' THEN
        DECLARE v_old_credit numeric; v_bal_after numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit
          FROM public.payments WHERE bill_id = v_replaces_id AND method = 'credit';
          IF v_old_credit > 0 THEN
            UPDATE public.customers SET balance = GREATEST(0, balance - v_old_credit)
            WHERE id = v_old_bill.customer_id RETURNING balance INTO v_bal_after;
            INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
            VALUES(v_old_bill.customer_id, v_replaces_id, 'credit', v_old_credit, v_bal_after,
                   'Auto-cancelled by redraft', v_operator_id);
          END IF;
        END;
      END IF;

      IF v_old_bill.customer_id != 1 THEN
        DECLARE v_net_pts numeric; v_pts_after numeric;
        BEGIN
          v_net_pts := COALESCE(v_old_bill.points_added,0) - COALESCE(v_old_bill.points_used,0);
          IF v_net_pts != 0 THEN
            UPDATE public.customers SET loyalty_points = GREATEST(0, loyalty_points - v_net_pts)
            WHERE id = v_old_bill.customer_id RETURNING loyalty_points INTO v_pts_after;
            INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
            VALUES(v_old_bill.customer_id, v_replaces_id, 'cancel_reversal', -v_net_pts, v_pts_after,
                   'Auto-cancelled by redraft', v_operator_id);
          END IF;
        END;
      END IF;
      UPDATE public.bills SET status = 'cancelled' WHERE id = v_replaces_id;
    END IF;
  END IF;

  -- Step 1: Stock pre-flight — skip non-stockable products
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      SELECT name, COALESCE(is_stockable, true) INTO v_pname, v_is_stockable
      FROM public.products WHERE id = v_pid FOR UPDATE;

      IF v_is_stockable THEN
        SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
        FROM public.stock_movements WHERE product_id = v_pid;
        IF v_current < v_base_units THEN
          RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
            v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
        END IF;
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);
  v_bill_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Step 3: Bill header
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status,
    subtotal, discount, total_amount, source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, v_bill_status,
    v_subtotal, v_discount, v_total, 'pos', v_idempotency_key, v_operator_id
  ) RETURNING id INTO v_bill_id;

  -- Step 4: Items + stock deduction (skip non-stockable)
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    SELECT COALESCE(is_stockable, true) INTO v_is_stockable
    FROM public.products WHERE id = (v_item->>'product_id')::bigint;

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

    IF v_is_stockable THEN
      PERFORM public.adjust_stock(
        (v_item->>'product_id')::bigint,
        -(v_item->>'base_units')::numeric,
        'sale', v_bill_id, 'bill',
        'Bill ' || v_bill_number, v_operator_id);
    END IF;
  END LOOP;

  -- Step 5: Payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES(v_bill_id, v_payment->>'method',
           (v_payment->>'amount')::numeric,
           NULLIF(v_payment->>'reference_number',''));
  END LOOP;

  -- Step 6: Credit ledger
  IF v_has_credit AND v_cust_id != 1 THEN
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT balance, credit_limit, credit_enforcement
      INTO   v_cust_balance, v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id FOR UPDATE;
      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;
      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
          v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES(v_cust_id, v_bill_id, 'debit', v_credit_amount,
           ROUND(v_new_balance, 2), 'Bill ' || v_bill_number, v_operator_id);
    UPDATE public.customers SET balance = ROUND(v_new_balance, 2) WHERE id = v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- Step 7: Loyalty
  IF v_cust_id != 1 THEN
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        IF v_curr_pts < v_points_used THEN
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES(v_cust_id, v_bill_id, 'redeem', -v_points_used,
               ROUND(v_curr_pts - v_points_used, 2),
               'Redeemed — Bill ' || v_bill_number, v_operator_id);
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2) WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active AND NOT v_has_credit AND v_loyalty_mode = 'earn' THEN
      DECLARE v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        IF (v_monthly_spent + v_total) >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET    loyalty_points        = ROUND(loyalty_points + v_points_added, 2),
                   loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE  id = v_cust_id;
            INSERT INTO public.loyalty_ledger(
              customer_id, bill_id, entry_type, points_change, balance_after,
              notes, expires_at, created_by)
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

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false);
END;
$$;

-- Also update cancel_bill and restore_bill to skip stock for non-stockable items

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
  v_is_stockable  boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT bi.product_id, bi.base_units FROM public.bill_items bi WHERE bi.bill_id = p_bill_id LOOP
    SELECT COALESCE(is_stockable, true) INTO v_is_stockable FROM public.products WHERE id = v_item.product_id;
    IF v_is_stockable THEN
      PERFORM public.adjust_stock(v_item.product_id, v_item.base_units, 'adjustment',
        p_bill_id, 'bill', 'Cancelled bill ' || v_bill.bill_number, p_operator_id);
    END IF;
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES(v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal,
           '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES(v_bill.customer_id, p_bill_id, 'cancel_reversal',
           (v_bill.points_used - v_bill.points_added), v_rolled_pts,
           '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES(p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$$;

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
  v_is_stockable  boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Stock check (only for stockable products)
  FOR v_item IN SELECT bi.product_id, bi.base_units FROM public.bill_items bi WHERE bi.bill_id = p_bill_id LOOP
    SELECT COALESCE(is_stockable, true) INTO v_is_stockable FROM public.products WHERE id = v_item.product_id;
    IF v_is_stockable THEN
      SELECT name INTO v_pname FROM public.products WHERE id = v_item.product_id FOR UPDATE;
      SELECT COALESCE(SUM(quantity_change), 0) INTO v_current_stock
      FROM public.stock_movements WHERE product_id = v_item.product_id;
      IF v_current_stock < v_item.base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
          v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal USING ERRCODE = 'P0002';
      END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES(v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
           '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  FOR v_item IN SELECT bi.product_id, bi.base_units FROM public.bill_items bi WHERE bi.bill_id = p_bill_id LOOP
    SELECT COALESCE(is_stockable, true) INTO v_is_stockable FROM public.products WHERE id = v_item.product_id;
    IF v_is_stockable THEN
      PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
        p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
    END IF;
  END LOOP;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES(v_bill.customer_id, p_bill_id, 'restore_regrant',
           (v_bill.points_added - v_bill.points_used), v_restored_pts,
           '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES(p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;
