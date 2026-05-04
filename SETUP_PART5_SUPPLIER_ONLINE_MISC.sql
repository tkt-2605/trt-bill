-- ============================================================
-- TRT ShopOS — Part 5: Supplier, Online, Portal & Misc
-- ============================================================

-- ── update_complete_bill ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id bigint; v_bill record; v_operator_id uuid; v_total numeric;
  v_subtotal numeric; v_discount numeric; v_loyalty_mode text; v_items_arr jsonb;
  v_payments_arr jsonb; v_item jsonb; v_old_item record; v_payment jsonb;
  v_idem_key text; v_prior_entity bigint; v_old_credit numeric := 0; v_new_credit numeric := 0;
  v_credit_delta numeric := 0; v_old_pts_add numeric := 0; v_new_pts_add numeric := 0;
  v_old_pts_used numeric := 0; v_new_pts_used numeric := 0; v_pts_earn_delta numeric := 0;
  v_pts_use_delta numeric := 0; v_pid bigint; v_base_units numeric; v_current numeric;
  v_pname text; v_promo record; v_curr_cust_bal numeric := 0; v_curr_cust_pts numeric := 0;
  v_cust_limit numeric; v_cust_enforce text; v_tracked boolean;
BEGIN
  v_bill_id := (p_data->>'bill_id')::bigint; v_operator_id := (p_data->>'operator_id')::uuid;
  v_total := (p_data->>'total_amount')::numeric; v_subtotal := (p_data->>'subtotal')::numeric;
  v_discount := COALESCE((p_data->>'discount')::numeric, 0); v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr := p_data->'items'; v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0); v_idem_key := NULLIF(p_data->>'idempotency_key', '');

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  IF v_idem_key IS NOT NULL THEN
    SELECT entity_id INTO v_prior_entity FROM public.activity_log WHERE action = 'EDIT_BILL' AND details->>'idempotency_key' = v_idem_key AND entity_id = v_bill_id LIMIT 1;
    IF v_prior_entity IS NOT NULL THEN RETURN jsonb_build_object('id', v_bill_id, 'idempotent', true, 'message', 'Edit already applied'); END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('update_complete_bill:' || v_bill_id::text));
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_NOT_EDITABLE' USING ERRCODE = 'P0042'; END IF;
  IF v_bill.bill_date != CURRENT_DATE THEN RAISE EXCEPTION 'BILL_NOT_SAME_DAY' USING ERRCODE = 'P0043'; END IF;

  v_old_pts_add := COALESCE(v_bill.points_added, 0); v_old_pts_used := COALESCE(v_bill.points_used, 0);
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0); END IF;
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

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add; v_pts_use_delta := v_new_pts_used - v_old_pts_used;

  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE = 'P0002';
    END IF;
    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE = 'P0007';
    END IF;
  END IF;

  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units, 'adjustment', v_bill_id, 'bill_edit_reverse', 'Edit reversal ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id; DELETE FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid := (v_item->>'product_id')::bigint; v_base_units := (v_item->>'base_units')::numeric;
    SELECT name, is_stock_tracked INTO v_pname, v_tracked FROM public.products WHERE id = v_pid FOR UPDATE;
    IF v_tracked THEN
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current FROM public.stock_movements sm WHERE sm.product_id = v_pid;
      IF v_current < v_base_units THEN RAISE EXCEPTION 'INSUFFICIENT_STOCK' USING ERRCODE = 'P0001'; END IF;
    END IF;
  END LOOP;

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(bill_id, product_id, sale_unit, qty, base_units, unit_price, price_per_base_unit, tier_id, tier_label, line_total, cgst_rate, cgst_amount, sgst_rate, sgst_amount, taxable_value)
    VALUES (v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric, (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric, NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''), (v_item->>'line_total')::numeric, COALESCE((v_item->>'cgst_rate')::numeric, 0), COALESCE((v_item->>'cgst_amount')::numeric, 0), COALESCE((v_item->>'sgst_rate')::numeric, 0), COALESCE((v_item->>'sgst_amount')::numeric, 0), COALESCE((v_item->>'taxable_value')::numeric, (v_item->>'line_total')::numeric));
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric, 'sale', v_bill_id, 'bill', 'Edit re-apply ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2) WHERE id = v_bill.customer_id;
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END, ABS(v_credit_delta), ROUND(v_curr_cust_bal + v_credit_delta, 2), 'Edit adjustment ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;
    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2) WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END, CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END, ROUND(v_curr_cust_pts - v_pts_use_delta, 2), 'Edit redeem adjustment ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;
    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2) WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END, CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END, ROUND(v_curr_cust_pts + v_pts_earn_delta, 2), 'Edit earn adjustment ' || v_bill.bill_number, v_operator_id);
    END IF;
  END IF;

  UPDATE public.bills SET status = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END, subtotal = v_subtotal, discount = v_discount, total_amount = v_total, points_added = v_new_pts_add, points_used = v_new_pts_used, updated_at = now() WHERE id = v_bill_id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'EDIT_BILL', 'bill', v_bill_id, jsonb_build_object('bill_number', v_bill.bill_number, 'new_total', v_total, 'idempotency_key', v_idem_key));
  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total, 'idempotent', false);
END; $$;

-- ── receive_purchase_order ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.receive_purchase_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  v_po_id bigint := (p_data->>'po_id')::bigint; v_pay_type text := COALESCE(p_data->>'pay_type', 'owed');
  v_pay_method text := p_data->>'pay_method'; v_paid_now numeric := COALESCE((p_data->>'paid_now')::numeric, 0);
  v_reference text := p_data->>'reference'; v_operator_id uuid := (p_data->>'operator_id')::uuid;
  v_po record; v_item jsonb; v_total numeric; v_paid numeric; v_owed numeric;
  v_curr_bal numeric; v_new_bal numeric; v_base_qty numeric; v_bpq numeric; v_prod_id bigint;
BEGIN
  SELECT po.*, s.balance AS supplier_balance INTO v_po FROM public.purchase_orders po JOIN public.suppliers s ON s.id = po.supplier_id WHERE po.id = v_po_id FOR UPDATE OF po;
  IF NOT FOUND THEN RAISE EXCEPTION 'PO_NOT_FOUND' USING ERRCODE = 'P0090'; END IF;
  IF v_po.status = 'received' THEN RAISE EXCEPTION 'PO_ALREADY_RECEIVED' USING ERRCODE = 'P0091'; END IF;
  IF v_po.status = 'cancelled' THEN RAISE EXCEPTION 'PO_CANCELLED' USING ERRCODE = 'P0092'; END IF;

  v_total := COALESCE(v_po.total_amount, 0);
  v_paid := CASE v_pay_type WHEN 'paid' THEN v_total WHEN 'owed' THEN 0 ELSE LEAST(v_paid_now, v_total) END;
  v_owed := v_total - v_paid;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_prod_id := (v_item->>'product_id')::bigint; v_bpq := COALESCE((v_item->>'base_unit_qty')::numeric, 1);
    v_base_qty := (v_item->>'qty_ordered')::numeric * v_bpq;
    PERFORM public.adjust_stock(v_prod_id, v_base_qty, 'purchase', v_po_id, 'purchase_order', 'PO ' || v_po.po_number || ' received', v_operator_id);
    DECLARE v_cost_per_base numeric := (v_item->>'unit_cost')::numeric / v_bpq;
    BEGIN
      IF v_cost_per_base > 0 THEN UPDATE public.products SET cost_price = ROUND(v_cost_per_base, 4), updated_at = now() WHERE id = v_prod_id; END IF;
    END;
  END LOOP;

  UPDATE public.purchase_orders SET status = 'received', payment_status = v_pay_type, received_date = CURRENT_DATE, payment_method = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_pay_method END, reference_number = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_reference END WHERE id = v_po_id;

  IF v_owed > 0 THEN
    SELECT s.balance INTO v_curr_bal FROM public.suppliers s WHERE s.id = v_po.supplier_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_owed, 2);
    INSERT INTO public.supplier_ledger(supplier_id, po_id, entry_type, amount, balance_after, notes)
    VALUES (v_po.supplier_id, v_po_id, 'debit', v_owed, v_new_bal, CASE v_pay_type WHEN 'split' THEN 'PO ' || v_po.po_number || ' — partial' ELSE 'PO ' || v_po.po_number || ' — pay later' END);
    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RECEIVE_PO', 'purchase_order', v_po_id, jsonb_build_object('po_number', v_po.po_number, 'supplier_id', v_po.supplier_id, 'total', v_total, 'paid', v_paid, 'owed', v_owed));
  RETURN jsonb_build_object('po_id', v_po_id, 'status', 'received', 'paid', v_paid, 'owed', v_owed);
END; $$;

-- ── record_supplier_payment ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.record_supplier_payment(p_supplier_id bigint, p_amount numeric, p_pay_type text, p_notes text DEFAULT NULL, p_reference text DEFAULT NULL, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_curr_bal numeric; v_new_bal numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0070'; END IF;
  SELECT s.balance INTO v_curr_bal FROM public.suppliers s WHERE s.id = p_supplier_id AND s.is_active = true FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'SUPPLIER_NOT_FOUND' USING ERRCODE = 'P0080'; END IF;
  IF p_amount > v_curr_bal THEN RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE' USING ERRCODE = 'P0081'; END IF;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);
  INSERT INTO public.supplier_ledger(supplier_id, entry_type, amount, balance_after, notes, created_by, reference_number)
  VALUES (p_supplier_id, 'credit', p_amount, v_new_bal, COALESCE(p_notes, 'Payment via ' || upper(p_pay_type) || CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END), p_operator_id, p_reference);
  UPDATE public.suppliers SET balance = v_new_bal, updated_by = p_operator_id WHERE id = p_supplier_id;
  RETURN jsonb_build_object('supplier_id', p_supplier_id, 'amount', p_amount, 'new_balance', v_new_bal);
END; $$;

-- ── reverse_purchase_order ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.reverse_purchase_order(p_po_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_po record; v_item record; v_total_owed numeric := 0; v_curr_bal numeric; v_new_bal numeric;
BEGIN
  SELECT po.*, s.balance AS supplier_balance INTO v_po FROM public.purchase_orders po JOIN public.suppliers s ON s.id = po.supplier_id WHERE po.id = p_po_id FOR UPDATE OF po;
  IF NOT FOUND THEN RAISE EXCEPTION 'PO_NOT_FOUND' USING ERRCODE = 'P0090'; END IF;
  IF v_po.status = 'cancelled' THEN RAISE EXCEPTION 'PO_ALREADY_CANCELLED' USING ERRCODE = 'P0093'; END IF;
  IF v_po.status != 'received' THEN RAISE EXCEPTION 'PO_NOT_RECEIVED' USING ERRCODE = 'P0094'; END IF;

  FOR v_item IN SELECT poi.product_id, poi.qty_ordered, poi.sale_unit FROM public.purchase_order_items poi WHERE poi.po_id = p_po_id LOOP
    DECLARE v_bpq numeric; v_base numeric;
    BEGIN
      SELECT COALESCE(base_unit_qty, 1) INTO v_bpq FROM public.unit_conversions WHERE product_id = v_item.product_id AND sale_unit = v_item.sale_unit LIMIT 1;
      v_base := v_item.qty_ordered * COALESCE(v_bpq, 1);
      PERFORM public.adjust_stock(v_item.product_id, -v_base, 'adjustment', p_po_id, 'purchase_order', 'Reversed PO ' || v_po.po_number, p_operator_id);
    END;
  END LOOP;

  UPDATE public.purchase_orders SET status = 'cancelled', updated_at = now() WHERE id = p_po_id;

  SELECT COALESCE(SUM(amount), 0) INTO v_total_owed FROM public.supplier_ledger WHERE po_id = p_po_id AND entry_type = 'debit';
  IF v_total_owed > 0 THEN
    SELECT balance INTO v_curr_bal FROM public.suppliers WHERE id = v_po.supplier_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_total_owed), 2);
    INSERT INTO public.supplier_ledger(supplier_id, po_id, entry_type, amount, balance_after, notes)
    VALUES (v_po.supplier_id, p_po_id, 'credit', v_total_owed, v_new_bal, 'Reversed PO ' || v_po.po_number);
    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'REVERSE_PO', 'purchase_order', p_po_id, jsonb_build_object('po_number', v_po.po_number, 'supplier_id', v_po.supplier_id, 'total_owed_reversed', v_total_owed));
  RETURN jsonb_build_object('po_id', p_po_id, 'po_number', v_po.po_number, 'status', 'cancelled');
END; $$;

-- ── reverse_supplier_entry ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.reverse_supplier_entry(p_entry_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_entry record; v_curr_bal numeric; v_new_bal numeric; v_change numeric;
BEGIN
  SELECT * INTO v_entry FROM public.supplier_ledger WHERE id = p_entry_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0082'; END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0083'; END IF;
  SELECT s.balance INTO v_curr_bal FROM public.suppliers s WHERE s.id = v_entry.supplier_id FOR UPDATE;
  v_change := CASE WHEN v_entry.entry_type = 'credit' THEN v_entry.amount ELSE -v_entry.amount END;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal + v_change), 2);
  INSERT INTO public.supplier_ledger(supplier_id, entry_type, amount, balance_after, notes, created_by)
  VALUES (v_entry.supplier_id, CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END, v_entry.amount, v_new_bal, '[REVERSED] ' || COALESCE(v_entry.notes, ''), p_operator_id);
  UPDATE public.supplier_ledger SET notes = '[CANCELLED] ' || COALESCE(notes, '') WHERE id = p_entry_id;
  UPDATE public.suppliers SET balance = v_new_bal, updated_by = p_operator_id WHERE id = v_entry.supplier_id;
  RETURN jsonb_build_object('entry_id', p_entry_id, 'new_balance', v_new_bal);
END; $$;

-- ── place_online_order ──────────────────────────────────────
CREATE OR REPLACE FUNCTION public.place_online_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_customer_id bigint; v_address_id bigint; v_order_id bigint; v_order_num text;
  v_total numeric := 0; v_subtotal numeric := 0; v_item jsonb; v_line_total numeric;
BEGIN
  v_customer_id := (p_data->>'customer_id')::bigint; v_address_id := (p_data->>'address_id')::bigint;
  PERFORM 1 FROM public.customers WHERE id = v_customer_id AND can_order_online = true AND is_active = true AND deleted_at IS NULL;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'CUSTOMER_NOT_ELIGIBLE'); END IF;
  v_order_num := 'ORD-' || LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0') || '-' || LPAD((EXTRACT(EPOCH FROM NOW())::bigint % 100000)::text, 5, '0');
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_line_total := (v_item->>'line_total')::numeric; v_subtotal := v_subtotal + v_line_total;
  END LOOP;
  v_total := v_subtotal;
  INSERT INTO public.online_orders(order_number, customer_id, address_id, status, subtotal, total_amount, payment_method, payment_status, placed_by)
  VALUES (v_order_num, v_customer_id, v_address_id, 'pending', v_subtotal, v_total, COALESCE(p_data->>'payment_method', 'cod'), 'pending', v_customer_id) RETURNING id INTO v_order_id;
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.online_order_items(order_id, product_id, sale_unit, qty, base_units, unit_price, line_total)
    VALUES (v_order_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric, (v_item->>'unit_price')::numeric, (v_item->>'line_total')::numeric);
  END LOOP;
  INSERT INTO public.online_order_events(order_id, to_status, notes) VALUES (v_order_id, 'pending', 'Order placed by customer');
  RETURN jsonb_build_object('id', v_order_id, 'order_number', v_order_num, 'total', v_total);
END; $$;

-- ── confirm_online_order ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.confirm_online_order(p_order_id bigint, p_operator_id uuid)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_prev_status text;
BEGIN
  SELECT status INTO v_prev_status FROM public.online_orders WHERE id = p_order_id FOR UPDATE;
  IF v_prev_status != 'pending' THEN RAISE EXCEPTION 'ORDER_NOT_PENDING' USING ERRCODE = 'P0030'; END IF;
  UPDATE public.online_orders SET status = 'confirmed', confirmed_at = now(), confirmed_by = p_operator_id WHERE id = p_order_id;
  INSERT INTO public.online_order_events(order_id, from_status, to_status, changed_by) VALUES (p_order_id, 'pending', 'confirmed', p_operator_id);
  RETURN jsonb_build_object('id', p_order_id, 'status', 'confirmed');
END; $$;

-- ── set_customer_portal_password (overloaded) ───────────────
CREATE OR REPLACE FUNCTION public.set_customer_portal_password(p_customer_id bigint, p_password text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020'; END IF;
  UPDATE public.customers SET portal_password_hash = crypt(p_password, gen_salt('bf', 10)), updated_at = now() WHERE id = p_customer_id;
END; $$;

CREATE OR REPLACE FUNCTION public.set_customer_portal_password(p_customer_id bigint, p_new_password text, p_old_password text DEFAULT NULL, p_first_setup boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_existing_hash text; v_caller_role text;
BEGIN
  IF length(p_new_password) < 6 THEN RAISE EXCEPTION 'Password too short' USING ERRCODE = 'P0020'; END IF;
  SELECT portal_password_hash INTO v_existing_hash FROM public.customers WHERE id = p_customer_id AND is_active = true AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0050'; END IF;
  IF p_first_setup THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = auth.uid() AND is_active = true;
    IF v_caller_role IS NULL THEN RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501'; END IF;
  ELSE
    IF p_old_password IS NULL OR length(trim(p_old_password)) = 0 THEN RAISE EXCEPTION 'CURRENT_PASSWORD_REQUIRED' USING ERRCODE = 'P0051'; END IF;
    IF v_existing_hash IS NULL THEN RAISE EXCEPTION 'NO_PASSWORD_SET' USING ERRCODE = 'P0052'; END IF;
    IF v_existing_hash <> crypt(p_old_password, v_existing_hash) THEN RAISE EXCEPTION 'WRONG_CURRENT_PASSWORD' USING ERRCODE = 'P0053'; END IF;
  END IF;
  UPDATE public.customers SET portal_password_hash = crypt(p_new_password, gen_salt('bf', 10)), updated_at = now() WHERE id = p_customer_id;
  RETURN jsonb_build_object('customer_id', p_customer_id, 'updated', true);
END; $$;

-- ── verify_customer_portal ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.verify_customer_portal(p_phone text, p_password text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_cust record;
BEGIN
  SELECT id, name, phone, email, loyalty_points, balance, credit_limit, can_order_online, portal_password_hash
  INTO v_cust FROM public.customers WHERE phone = p_phone AND is_active = true AND deleted_at IS NULL AND can_order_online = true;
  IF NOT FOUND THEN RETURN jsonb_build_object('error', 'CUSTOMER_NOT_FOUND'); END IF;
  IF NOT (v_cust.portal_password_hash = crypt(p_password, v_cust.portal_password_hash)) THEN RETURN jsonb_build_object('error', 'INVALID_PASSWORD'); END IF;
  UPDATE public.customers SET portal_last_login = now() WHERE id = v_cust.id;
  RETURN jsonb_build_object('id', v_cust.id, 'name', v_cust.name, 'phone', v_cust.phone, 'email', v_cust.email, 'loyalty_points', v_cust.loyalty_points, 'balance', v_cust.balance, 'credit_limit', v_cust.credit_limit);
END; $$;

-- ── reset_all_data ──────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.reset_all_data() RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  TRUNCATE TABLE public.bill_return_items, public.bill_returns, public.bill_items, public.payments, public.bills, public.credit_ledger, public.loyalty_ledger, public.stock_movements, public.purchase_order_items, public.purchase_orders, public.cash_movements, public.cash_sessions, public.activity_log, public.audit_log, public.login_attempts, public.customers, public.suppliers, public.products, public.product_price_tiers, public.supplier_products, public.categories, public.quotation_items, public.quotations, public.online_order_items, public.online_order_events, public.online_orders, public.payment_gateway_txns, public.unit_conversions, public.stock_reorder_levels, public.customer_addresses, public.supplier_ledger RESTART IDENTITY CASCADE;
  INSERT INTO public.customers (id, name, phone, balance, is_active) VALUES (1, 'Walk-in Customer', '0000000000', 0, true);
  PERFORM setval(pg_get_serial_sequence('public.customers', 'id'), 2, false);
END; $$;

-- ── reset_transactions_only ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.reset_transactions_only() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  TRUNCATE TABLE public.bill_return_items, public.bill_returns, public.bill_items, public.payments, public.bills, public.credit_ledger, public.loyalty_ledger, public.stock_movements, public.cash_movements, public.cash_sessions, public.activity_log, public.audit_log, public.purchase_order_items, public.purchase_orders, public.quotation_items, public.quotations, public.supplier_ledger RESTART IDENTITY CASCADE;
  UPDATE public.customers SET balance = 0, loyalty_points = 0;
  UPDATE public.suppliers SET balance = 0;
END; $$;

-- ============================================================
-- TRT ShopOS — SEED DATA
-- ============================================================

INSERT INTO public.customers (id, name, phone, balance, is_active)
VALUES (1, 'Walk-in Customer', '0000000000', 0, true)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.promo_settings (id, is_active, threshold_amount, points_earn_rate, discount_percent, points_expiry_days)
VALUES (1, true, 5000, 1.00, 5.00, 90)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.products (id, name, brand, base_price, is_stock_tracked, discount_ineligible)
VALUES (4, 'Loose item wrapper', 'System', 0, false, true)
ON CONFLICT (id) DO NOTHING;
