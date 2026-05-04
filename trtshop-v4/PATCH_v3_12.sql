-- ==============================================================================
-- TRT ShopOS PATCH v3.12 — Post-QA Edge Case Fixes
-- N-08: Loyalty double-count bug on evaluate
-- N-09/N-10: adjust_stock bypass for untracked items
-- N-07b: return_bill GREATEST(0,...) floor protection
-- ==============================================================================

-- ============================================================
-- N-09 / N-10: adjust_stock bypass for untracked products
-- Safely prevents negative drift for loose items that accumulate
-- sale logs over time but no inventory purchases. 
-- ============================================================
CREATE OR REPLACE FUNCTION public.adjust_stock(p_product_id bigint, p_change numeric, p_type text, p_ref_id bigint DEFAULT NULL::bigint, p_ref_type text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tracked boolean;
BEGIN
  -- N-09/N-10 FIX: Only append stock movements if the product is tracked.
  SELECT is_stock_tracked INTO v_tracked FROM public.products WHERE id = p_product_id;
  
  IF v_tracked THEN
    INSERT INTO public.stock_movements
      (product_id, movement_type, quantity_change, reference_id, reference_type, notes, created_by)
    VALUES
      (p_product_id, p_type, p_change, p_ref_id, p_ref_type, p_notes, p_operator_id);
  END IF;

  UPDATE public.products
  SET updated_at = now(), updated_by = p_operator_id
  WHERE id = p_product_id;
END;
$function$;

-- ============================================================
-- N-07b: return_bill floor protection addition
-- Ensures v_new_bal never dives negative when using pro-rated
-- refund share, as a safety fallback.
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
  v_credit_amt       numeric := 0;
  v_credit_share     numeric := 0;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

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

  v_credit_share := ROUND(v_credit_amt * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
  
  IF v_bill.customer_id != 1 AND v_credit_share > 0 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- N-07b FIX: Apply floor defensively
    v_new_bal := GREATEST(0, ROUND(COALESCE(v_curr_bal, 0) - v_credit_share, 2));
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_credit_share, v_new_bal,
            '[RETURN] Store Credit Reversal for bill ' || v_bill.bill_number, v_operator_id);
            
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
-- Fix N-08: create_complete_bill loyalty logic duplicate count
-- ============================================================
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
    IF FOUND THEN RETURN jsonb_build_object('id',v_existing.id,'bill_number',v_existing.bill_number,'idempotent',true); END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE='P0011'; END IF;
  IF v_cust_id IS NULL THEN RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE='P0012'; END IF;
  IF v_points_used > v_total THEN RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE='P0008'; END IF;

  -- Auto-cancel same-day prior bill (D-03)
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

  -- Insert items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_items(bill_id,product_id,sale_unit,qty,base_units,unit_price,price_per_base_unit,tier_id,tier_label,line_total)
    VALUES(v_bill_id,(v_item->>'product_id')::bigint,v_item->>'sale_unit',
           (v_item->>'qty')::numeric,(v_item->>'base_units')::numeric,
           (v_item->>'unit_price')::numeric,(v_item->>'price_per_base')::numeric,
           NULLIF(v_item->>'tier_id','')::bigint,NULLIF(v_item->>'tier_label','.'),
           (v_item->>'line_total')::numeric);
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

  -- Apply credit ledger changes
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

  -- Loyalty Logic UPDATE
  SELECT * INTO v_promo FROM public.promo_settings WHERE id=1;
  IF v_cust_id!=1 AND v_promo.is_active THEN
    IF v_loyalty_mode='earn' AND v_has_credit AND v_credit_amount>=v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE='P0050';
    END IF;

    -- Redeem points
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

    -- Earn points
    IF v_loyalty_mode='earn' THEN
      DECLARE
        v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        -- FIX N-08: v_monthly_spent already includes this bill because it was INSERTED above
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

  RETURN jsonb_build_object('id',v_bill_id,'bill_number',v_bill_number,'status',v_bill_status,'replaced',(v_replaces_id IS NOT NULL));
END;
$function$;

-- Permissions
REVOKE EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
