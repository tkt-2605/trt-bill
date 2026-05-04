-- ==============================================================================
-- TRT ShopOS PATCH v3.10 — Source Sync for QA Fixes
-- Syncs source files with live DB for open bugs:
-- N-02: update_complete_bill — added cancelled-bill guard & is_stock_tracked
-- N-03: return_bill — pro-rate loyalty reversal (not all-or-nothing)
-- N-04: return_bill — double-return guard (qty cap)
-- N-05: restore_bill — restore credit bills to 'unpaid'
-- N-06: clear_credit_bill — use credit_portion from payments, not total_amount
-- ==============================================================================

-- ============================================================
-- N-05 + N-06: restore_bill
-- ============================================================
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

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
      p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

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

-- ============================================================
-- N-06: clear_credit_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.clear_credit_bill(p_bill_id bigint, p_pay_type text, p_reference text DEFAULT NULL::text, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill           record;
  v_cust           record;
  v_credit_portion numeric;
  v_new_bal        numeric;
BEGIN
  SELECT b.*, c.balance AS cust_balance, c.name AS cust_name
  INTO   v_bill
  FROM   public.bills b
  JOIN   public.customers c ON c.id = b.customer_id
  WHERE  b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'paid' THEN RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048'; END IF;
  IF v_bill.customer_id = 1 THEN RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049'; END IF;

  SELECT COALESCE(SUM(amount), 0)
  INTO   v_credit_portion
  FROM   public.payments
  WHERE  bill_id = p_bill_id AND method = 'credit';

  IF v_credit_portion <= 0 THEN
    RAISE EXCEPTION 'NO_CREDIT_PAYMENTS: bill has no credit payment rows' USING ERRCODE = 'P0049';
  END IF;

  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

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
$function$;

-- ============================================================
-- N-02: update_complete_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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
  v_tracked       boolean;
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

  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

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
    jsonb_build_object('bill_number', v_bill.bill_number, 'new_total', v_total,
                       'credit_delta', v_credit_delta, 'pts_earn_delta', v_pts_earn_delta));

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$function$;

-- ============================================================
-- N-03 + N-04: return_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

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

  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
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
$function$;

-- ============================================================
-- D-05: update_product_atomic atomicity + is_stock_tracked
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_id       bigint := (p_data->>'id')::bigint;
  v_conv     jsonb;
  v_tier     jsonb;
  v_caller   text;
BEGIN
  SELECT role INTO v_caller FROM public.profiles
  WHERE id = auth.uid() AND is_active = true;
  IF v_caller NOT IN ('admin','stock_manager') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_PRODUCT_ID' USING ERRCODE = 'P0060';
  END IF;
  UPDATE public.products SET
    name                = p_data->>'name',
    brand               = NULLIF(p_data->>'brand',''),
    barcode             = NULLIF(p_data->>'barcode',''),
    hsn_code            = NULLIF(p_data->>'hsn_code',''),
    base_price          = (p_data->>'base_price')::numeric,
    cost_price          = NULLIF(p_data->>'cost_price','')::numeric,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, false),
    return_ineligible   = COALESCE((p_data->>'return_ineligible')::boolean, false),
    is_stock_tracked    = COALESCE((p_data->>'is_stock_tracked')::boolean, true),
    updated_by          = auth.uid(),
    updated_at          = now()
  WHERE id = v_id;
  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels(product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE SET reorder_level = EXCLUDED.reorder_level;
  END IF;
  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions','[]'::jsonb)) LOOP
    IF (v_conv->>'sale_unit') IS NOT NULL AND (v_conv->>'base_unit_qty')::numeric > 0 THEN
      INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty)
      VALUES (v_id, trim(v_conv->>'sale_unit'), (v_conv->>'base_unit_qty')::numeric);
    END IF;
  END LOOP;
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
$function$;

-- Grants
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.update_product_atomic(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_product_atomic(jsonb) TO authenticated;
