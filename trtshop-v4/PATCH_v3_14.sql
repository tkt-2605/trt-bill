-- ==============================================================================
-- TRT ShopOS PATCH v3.14 — Store Credit Return Fix
-- Properly assigns full refund value as Store Credit for registered users.
-- Replaces the restrictive N-07b fix which capped store credit to existing debt.
-- ==============================================================================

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

  -- STORE CREDIT FIX: Full refund becomes store credit unconditionally for registered users
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- Subtract refund from balance (negative balance = positive store credit)
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit Refund for bill ' || v_bill.bill_number, v_operator_id);
            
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

-- Ensure permissions
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
