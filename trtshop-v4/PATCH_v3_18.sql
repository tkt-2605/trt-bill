-- ═══════════════════════════════════════════════════════════════════════════
-- PATCH_v3_18.sql — Regular GST Payer Transition (Intra-state CGST + SGST)
-- ═══════════════════════════════════════════════════════════════════════════
--   1. Drops legacy products.display_name (duplicate of products.name)
--   2. Adds atomic CGST/SGST columns to bill_items + bill_return_items
--   3. Rewrites update_product_atomic so dropping display_name is safe
--   4. Rewrites create_complete_bill / update_complete_bill / return_bill so
--      every line carries its own (cgst_rate, cgst_amount, sgst_rate,
--      sgst_amount, taxable_value) and returns reverse the same atomically
--   5. Backfills historical rows with 0% tax (legacy Composition / Bill of
--      Supply era — those bills legally carried no GST recovery).
--   6. Re-asserts the products.category_id → categories(id) FK (idempotent).
--
-- Cash / stock / loyalty ledger flows are PRESERVED VERBATIM. The only
-- behavioural delta is the per-line tax split now persisted on every
-- forward and reverse transaction.
-- ═══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ─────────────────────────────────────────────────────────────────────────
-- 1. Schema additions
-- ─────────────────────────────────────────────────────────────────────────

-- bill_items: per-line tax split. line_total continues to mean the customer-
-- facing tax-inclusive line total; taxable_value is the ex-tax base.
ALTER TABLE public.bill_items
  ADD COLUMN IF NOT EXISTS cgst_rate     numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cgst_amount   numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS sgst_rate     numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS sgst_amount   numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS taxable_value numeric NOT NULL DEFAULT 0;

ALTER TABLE public.bill_items
  ADD CONSTRAINT bill_items_cgst_nonneg CHECK (cgst_amount >= 0 AND cgst_rate >= 0) NOT VALID;
ALTER TABLE public.bill_items VALIDATE CONSTRAINT bill_items_cgst_nonneg;

ALTER TABLE public.bill_items
  ADD CONSTRAINT bill_items_sgst_nonneg CHECK (sgst_amount >= 0 AND sgst_rate >= 0) NOT VALID;
ALTER TABLE public.bill_items VALIDATE CONSTRAINT bill_items_sgst_nonneg;

-- Backfill: historical rows are legacy Bill-of-Supply (no GST) — keep zeros,
-- and set taxable_value = line_total so reports stay coherent.
UPDATE public.bill_items
SET taxable_value = line_total
WHERE taxable_value = 0 AND line_total IS NOT NULL;

-- bill_return_items: store the tax that was reversed on each refund line.
ALTER TABLE public.bill_return_items
  ADD COLUMN IF NOT EXISTS cgst_amount numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS sgst_amount numeric NOT NULL DEFAULT 0;

CREATE INDEX IF NOT EXISTS idx_bill_items_bill_id_v318    ON public.bill_items(bill_id);
CREATE INDEX IF NOT EXISTS idx_bill_return_items_bill_v318 ON public.bill_return_items(return_id);

-- ─────────────────────────────────────────────────────────────────────────
-- 2. Re-assert categories FK (idempotent — already present in v3.17 but we
--    guarantee it here so a bare DB still gets the constraint)
-- ─────────────────────────────────────────────────────────────────────────
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'products_category_id_fkey'
      AND conrelid = 'public.products'::regclass
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_category_id_fkey
      FOREIGN KEY (category_id) REFERENCES public.categories(id) ON DELETE SET NULL;
  END IF;
END$$;

-- ─────────────────────────────────────────────────────────────────────────
-- 3. Replace update_product_atomic — strip display_name reference BEFORE
--    we drop the column, otherwise dropping it would invalidate the RPC.
-- ─────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
AS $function$
DECLARE
  v_id   bigint;
  v_conv jsonb;
  v_tier jsonb;
BEGIN
  v_id := (p_data->>'id')::bigint;

  UPDATE public.products SET
    name                = COALESCE(p_data->>'name', name),
    brand               = NULLIF(p_data->>'brand', ''),
    barcode             = NULLIF(p_data->>'barcode', ''),
    hsn_code            = NULLIF(p_data->>'hsn_code', ''),
    category_id         = CASE WHEN p_data ? 'category_id' THEN
                            NULLIF(p_data->>'category_id', '')::bigint
                          ELSE category_id END,
    base_price          = COALESCE((p_data->>'base_price')::numeric, base_price),
    cost_price          = CASE WHEN p_data->>'cost_price' IS NOT NULL AND p_data->>'cost_price' != ''
                               THEN (p_data->>'cost_price')::numeric ELSE cost_price END,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, discount_ineligible),
    return_ineligible   = COALESCE((p_data->>'return_ineligible')::boolean, return_ineligible),
    is_stock_tracked    = COALESCE((p_data->>'is_stock_tracked')::boolean, is_stock_tracked),
    tax_rate            = CASE WHEN p_data ? 'tax_rate' THEN
                            CASE WHEN p_data->>'tax_rate' IS NOT NULL AND p_data->>'tax_rate' != ''
                                 THEN (p_data->>'tax_rate')::numeric ELSE NULL END
                          ELSE tax_rate END,
    updated_at          = now()
  WHERE id = v_id;

  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels (product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE SET reorder_level = EXCLUDED.reorder_level;
  END IF;

  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions', '[]'::jsonb)) LOOP
    INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty)
    VALUES (v_id, v_conv->>'sale_unit', (v_conv->>'base_unit_qty')::numeric);
  END LOOP;

  DELETE FROM public.product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers', '[]'::jsonb)) LOOP
    INSERT INTO public.product_price_tiers(product_id, label, min_base_qty, price_per_base_unit)
    VALUES (v_id, v_tier->>'label', (v_tier->>'min_base_qty')::numeric, (v_tier->>'price_per_base_unit')::numeric);
  END LOOP;

  RETURN jsonb_build_object('success', true, 'id', v_id);
END;
$function$;

-- ─────────────────────────────────────────────────────────────────────────
-- 4. NOW it is safe to drop the legacy column.
-- ─────────────────────────────────────────────────────────────────────────
ALTER TABLE public.products DROP COLUMN IF EXISTS display_name;

-- ─────────────────────────────────────────────────────────────────────────
-- 5. Replace create_complete_bill — accepts/stores per-line CGST/SGST.
-- ─────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
AS $function$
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
  v_replaces_id     bigint;
  v_old_bill        record;
  v_pay_item        jsonb;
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

  -- Idempotency
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN RETURN jsonb_build_object('id',v_existing.id,'bill_number',v_existing.bill_number,'idempotent',true,'points_added',0); END IF;
  END IF;

  IF v_total IS NULL OR v_total <= 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE='P0011'; END IF;
  IF v_cust_id IS NULL THEN RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE='P0012'; END IF;
  IF v_points_used > v_total THEN RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE='P0008'; END IF;

  -- Auto-cancel same-day prior bill (D-03) — UNCHANGED
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO v_old_bill FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      FOR v_item IN SELECT * FROM jsonb_array_elements(
        (SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',bi.product_id,'base_units',bi.base_units)),'[]'::jsonb)
         FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id)
      ) LOOP
        PERFORM public.adjust_stock((v_item->>'product_id')::bigint,(v_item->>'base_units')::numeric,
          'cancel_restore',v_replaces_id,'bill','Auto-cancelled by redraft',v_operator_id);
      END LOOP;

      IF v_old_bill.status = 'unpaid' THEN
        DECLARE v_old_credit numeric; v_bal_after_credit numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit FROM public.payments WHERE bill_id=v_replaces_id AND method='credit';
          IF v_old_credit > 0 THEN
            UPDATE public.customers SET balance=GREATEST(0,balance-v_old_credit)
              WHERE id=v_old_bill.customer_id RETURNING balance INTO v_bal_after_credit;
            INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'credit',v_old_credit,v_bal_after_credit,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      IF v_old_bill.customer_id != 1 THEN
        DECLARE v_net_pts numeric := COALESCE(v_old_bill.points_added,0)-COALESCE(v_old_bill.points_used,0); v_pts_after numeric;
        BEGIN
          IF v_net_pts != 0 THEN
            UPDATE public.customers SET loyalty_points=GREATEST(0,loyalty_points-v_net_pts)
              WHERE id=v_old_bill.customer_id RETURNING loyalty_points INTO v_pts_after;
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'cancel_reversal',-v_net_pts,v_pts_after,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      UPDATE public.bills SET status='cancelled' WHERE id=v_replaces_id;
    END IF;
  END IF;

  -- Stock pre-flight
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
      v_tracked    boolean;
    BEGIN
      SELECT name, is_stock_tracked INTO v_pname, v_tracked FROM public.products WHERE id = v_pid FOR UPDATE;
      IF v_tracked THEN
        SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
        FROM public.stock_movements WHERE product_id = v_pid;
        IF v_current < v_base_units THEN
          RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
            v_pname, v_current, v_base_units USING ERRCODE='P0001';
        END IF;
      END IF;
    END;
  END LOOP;

  -- Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int%100)::text,2,'0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int+1)%100)::text,2,'0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Payment status
  v_bill_status := 'paid';
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      IF (v_pay_item->>'method')='credit' THEN
        v_has_credit:=true;
        v_credit_amount:=v_credit_amount+COALESCE((v_pay_item->>'amount')::numeric,0);
      END IF;
    END LOOP;
    IF v_has_credit THEN v_bill_status:='unpaid'; END IF;
  ELSIF v_method='credit' THEN
    v_has_credit:=true; v_credit_amount:=v_total; v_bill_status:='unpaid';
  END IF;

  -- Insert bill
  INSERT INTO public.bills(bill_number,customer_id,bill_date,status,subtotal,discount,total_amount,source,idempotency_key,created_by)
  VALUES(v_bill_number,v_cust_id,CURRENT_DATE,v_bill_status,v_subtotal,v_discount,v_total,'pos',v_idempotency_key,v_operator_id)
  RETURNING id INTO v_bill_id;

  -- Insert items + deduct stock — NEW: persist CGST/SGST split
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total,
      cgst_rate, cgst_amount, sgst_rate, sgst_amount, taxable_value
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id','')::bigint, NULLIF(v_item->>'tier_label','.'),
      (v_item->>'line_total')::numeric,
      COALESCE((v_item->>'cgst_rate')::numeric,    0),
      COALESCE((v_item->>'cgst_amount')::numeric,  0),
      COALESCE((v_item->>'sgst_rate')::numeric,    0),
      COALESCE((v_item->>'sgst_amount')::numeric,  0),
      COALESCE((v_item->>'taxable_value')::numeric, (v_item->>'line_total')::numeric)
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint,-(v_item->>'base_units')::numeric,
      'sale',v_bill_id,'bill','Bill '||v_bill_number,v_operator_id);
  END LOOP;

  -- Insert payments
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      INSERT INTO public.payments(bill_id,method,amount,reference_number)
      VALUES(v_bill_id,v_pay_item->>'method',(v_pay_item->>'amount')::numeric,NULLIF(v_pay_item->>'reference_number',''));
    END LOOP;
  ELSE
    INSERT INTO public.payments(bill_id,method,amount,reference_number)
    VALUES(v_bill_id,v_method,v_total,NULLIF(p_data->>'reference_number',''));
  END IF;

  -- Credit ledger — UNCHANGED
  IF v_has_credit AND v_cust_id!=1 THEN
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
    SELECT balance INTO v_cust_balance FROM public.customers WHERE id=v_cust_id;
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit,credit_enforcement INTO v_limit,v_enforcement FROM public.customers WHERE id=v_cust_id;
      v_new_balance:=COALESCE(v_cust_balance,0)+v_credit_amount;
      IF v_enforcement='hard' AND v_new_balance>v_limit THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE='P0002'; END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
    VALUES(v_cust_id,v_bill_id,'debit',v_credit_amount,ROUND(v_cust_balance+v_credit_amount,2),'Bill '||v_bill_number,v_operator_id);
    UPDATE public.customers SET balance=ROUND(v_cust_balance+v_credit_amount,2) WHERE id=v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
  END IF;

  -- Loyalty — UNCHANGED
  SELECT * INTO v_promo FROM public.promo_settings WHERE id=1;
  IF v_cust_id!=1 AND v_promo.is_active THEN
    IF v_loyalty_mode='earn' AND v_has_credit AND v_credit_amount>=v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE='P0050';
    END IF;

    IF v_points_used>0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id=v_cust_id;
        IF v_curr_pts<v_points_used THEN RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE='P0007'; END IF;
        UPDATE public.customers SET loyalty_points=ROUND(loyalty_points-v_points_used,2) WHERE id=v_cust_id;
        INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
        SELECT v_cust_id,v_bill_id,'redeem',-v_points_used,ROUND(loyalty_points,2),
               'Redeemed — Bill '||v_bill_number,v_operator_id FROM public.customers WHERE id=v_cust_id;
        UPDATE public.bills SET points_used=v_points_used WHERE id=v_bill_id;
      END;
    END IF;

    IF v_loyalty_mode='earn' THEN
      DECLARE v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        IF v_monthly_spent >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET loyalty_points = ROUND(loyalty_points + v_points_added, 2),
                loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE id = v_cust_id;
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,expires_at,created_by)
            SELECT v_cust_id,v_bill_id,'earn',v_points_added,ROUND(loyalty_points,2),
                   'Earned — Bill '||v_bill_number,NOW()+(v_promo.points_expiry_days||' days')::interval,v_operator_id
            FROM public.customers WHERE id=v_cust_id;
            UPDATE public.bills SET points_added=v_points_added WHERE id=v_bill_id;
          END IF;
        END IF;
      END;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'id',           v_bill_id,
    'bill_number',  v_bill_number,
    'status',       v_bill_status,
    'replaced',     (v_replaces_id IS NOT NULL),
    'points_added', v_points_added
  );
END;
$function$;

-- ─────────────────────────────────────────────────────────────────────────
-- 6. Replace update_complete_bill — same per-line tax persistence on edit.
-- ─────────────────────────────────────────────────────────────────────────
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

  -- Reverse old stock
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

  -- Insert new items + re-apply stock — with per-line CGST/SGST
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total,
      cgst_rate, cgst_amount, sgst_rate, sgst_amount, taxable_value
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric,
      COALESCE((v_item->>'cgst_rate')::numeric,    0),
      COALESCE((v_item->>'cgst_amount')::numeric,  0),
      COALESCE((v_item->>'sgst_rate')::numeric,    0),
      COALESCE((v_item->>'sgst_amount')::numeric,  0),
      COALESCE((v_item->>'taxable_value')::numeric, (v_item->>'line_total')::numeric)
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

-- ─────────────────────────────────────────────────────────────────────────
-- 7. Replace return_bill — server-derives proportional CGST/SGST reversal
--    per return line from the source bill_item, and persists it on
--    bill_return_items so tax reports can subtract reversed tax cleanly.
-- ─────────────────────────────────────────────────────────────────────────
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
  v_total_cgst_rev   numeric := 0;
  v_total_sgst_rev   numeric := 0;
  v_return_id        bigint;
  v_curr_bal         numeric;
  v_new_bal          numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
  v_refund_ratio     numeric;

  v_src_qty          numeric;
  v_src_cgst         numeric;
  v_src_sgst         numeric;
  v_line_cgst_rev    numeric;
  v_line_sgst_rev    numeric;
  v_line_ratio       numeric;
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

  -- Insert return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  -- Insert detail rows + restore stock + derive tax reversal per line
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT qty, cgst_amount, sgst_amount
    INTO   v_src_qty, v_src_cgst, v_src_sgst
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    -- Server-computed proportional tax reversal — single source of truth.
    -- (Frontend may also pass cgst_amount / sgst_amount; we trust the DB
    -- calc to avoid client-server divergence.)
    v_line_ratio    := CASE WHEN v_src_qty > 0 THEN v_new_return_qty / v_src_qty ELSE 0 END;
    v_line_cgst_rev := ROUND(COALESCE(v_src_cgst, 0) * v_line_ratio, 2);
    v_line_sgst_rev := ROUND(COALESCE(v_src_sgst, 0) * v_line_ratio, 2);
    v_total_cgst_rev := v_total_cgst_rev + v_line_cgst_rev;
    v_total_sgst_rev := v_total_sgst_rev + v_line_sgst_rev;

    INSERT INTO public.bill_return_items(
      return_id, bill_item_id, product_id,
      qty_returned, base_units_returned, refund_amount,
      cgst_amount, sgst_amount
    ) VALUES (
      v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
      (v_item->>'product_id')::bigint, v_new_return_qty,
      (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric,
      v_line_cgst_rev, v_line_sgst_rev
    );

    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number, v_operator_id
    );
  END LOOP;

  -- Loyalty proportional reversal — UNCHANGED
  IF v_bill.customer_id != 1 AND v_bill.total_amount > 0 THEN
    v_refund_ratio := v_total_refund / v_bill.total_amount;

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
          UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_earned_share, v_new_pts,
                  '[RETURN] Refund — earn clawback for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_added = GREATEST(0, points_added - v_earned_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;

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
          UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_refund', v_used_share, v_new_pts,
                  '[RETURN] Refund — redeemed points returned for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_used = GREATEST(0, points_used - v_used_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;
  END IF;

  -- Store-credit refund for registered customers (walk-ins receive cash from
  -- drawer — frontend logs that via record_cash_movement('out')).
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
                       'cgst_reversed', ROUND(v_total_cgst_rev, 2),
                       'sgst_reversed', ROUND(v_total_sgst_rev, 2),
                       'refund_ratio', CASE WHEN v_bill.total_amount > 0
                                            THEN ROUND(v_total_refund / v_bill.total_amount, 4)
                                            ELSE NULL END));

  RETURN jsonb_build_object(
    'return_id',     v_return_id,
    'bill_id',       v_bill_id,
    'total_refund',  ROUND(v_total_refund, 2),
    'cgst_reversed', ROUND(v_total_cgst_rev, 2),
    'sgst_reversed', ROUND(v_total_sgst_rev, 2)
  );
END;
$function$;

COMMIT;

-- ═══════════════════════════════════════════════════════════════════════════
-- POST-DEPLOY SANITY (read-only — run separately after migration commits)
-- ═══════════════════════════════════════════════════════════════════════════
-- SELECT count(*) FROM information_schema.columns
--  WHERE table_schema='public' AND table_name='products' AND column_name='display_name';   -- expect 0
-- SELECT count(*) FROM information_schema.columns
--  WHERE table_schema='public' AND table_name='bill_items' AND column_name IN
--        ('cgst_rate','cgst_amount','sgst_rate','sgst_amount','taxable_value');             -- expect 5
-- SELECT count(*) FROM information_schema.columns
--  WHERE table_schema='public' AND table_name='bill_return_items'
--    AND column_name IN ('cgst_amount','sgst_amount');                                      -- expect 2
