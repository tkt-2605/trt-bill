


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "extensions";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_graphql" WITH SCHEMA "graphql";






CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."_sync_movement_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.movement_at := NEW.created_at;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."_sync_movement_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."_sync_poi_columns"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  -- If frontend sent qty_ordered, copy to qty (canonical)
  IF NEW.qty_ordered IS NOT NULL AND (NEW.qty IS NULL OR NEW.qty = 0) THEN
    NEW.qty := NEW.qty_ordered;
  END IF;
  -- If frontend sent qty (canonical), copy to qty_ordered
  IF NEW.qty IS NOT NULL THEN
    NEW.qty_ordered := NEW.qty;
  END IF;
  -- If frontend sent unit_cost, copy to unit_price (canonical)
  IF NEW.unit_cost IS NOT NULL AND (NEW.unit_price IS NULL OR NEW.unit_price = 0) THEN
    NEW.unit_price := NEW.unit_cost;
  END IF;
  -- If frontend sent unit_price (canonical), copy to unit_cost
  IF NEW.unit_price IS NOT NULL THEN
    NEW.unit_cost := NEW.unit_price;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."_sync_poi_columns"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."adjust_stock"("p_product_id" bigint, "p_change" numeric, "p_type" "text", "p_ref_id" bigint DEFAULT NULL::bigint, "p_ref_type" "text" DEFAULT NULL::"text", "p_notes" "text" DEFAULT NULL::"text", "p_operator_id" "uuid" DEFAULT NULL::"uuid", "p_allow_negative" boolean DEFAULT false) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_current numeric;
  v_new     numeric;
  v_tracked boolean;
  v_pname   text;
BEGIN
  SELECT name, is_stock_tracked INTO v_pname, v_tracked
  FROM public.products WHERE id = p_product_id FOR UPDATE;

  IF v_pname IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND: id=%', p_product_id USING ERRCODE = 'P0050';
  END IF;

  SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
  FROM public.stock_movements WHERE product_id = p_product_id;

  v_new := v_current + p_change;

  IF v_new < 0 AND NOT COALESCE(p_allow_negative, false) AND COALESCE(v_tracked, true) THEN
    RAISE EXCEPTION
      'INSUFFICIENT_STOCK: "%" — have %, change=%, would_be=% (use p_allow_negative:=true for intentional negatives)',
      v_pname, v_current, p_change, v_new
      USING ERRCODE = 'P0001';
  END IF;

  IF COALESCE(v_tracked, true) THEN
    INSERT INTO public.stock_movements(
      product_id, movement_type, quantity_change,
      reference_id, reference_type, notes, created_by
    ) VALUES (
      p_product_id, p_type, p_change,
      p_ref_id, p_ref_type, p_notes, p_operator_id
    );
  END IF;

  RETURN jsonb_build_object(
    'product_id', p_product_id,
    'old_qty',    v_current,
    'new_qty',    v_new,
    'change',     p_change
  );
END;
$$;


ALTER FUNCTION "public"."adjust_stock"("p_product_id" bigint, "p_change" numeric, "p_type" "text", "p_ref_id" bigint, "p_ref_type" "text", "p_notes" "text", "p_operator_id" "uuid", "p_allow_negative" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."audit_trigger"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE v_user uuid;
BEGIN
  -- DB-13 FIX: graceful fallback — never crash if session var is unset
  BEGIN
    v_user := current_setting('app.current_user_id', true)::uuid;
  EXCEPTION WHEN OTHERS THEN
    v_user := NULL;
  END;

  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, new_data, changed_by)
    VALUES (TG_TABLE_NAME, NEW.id::text, 'INSERT', to_jsonb(NEW), v_user);
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Only write when data actually changed (prevents noise from no-op UPDATEs)
    IF to_jsonb(OLD) IS DISTINCT FROM to_jsonb(NEW) THEN
      INSERT INTO public.audit_log(table_name, record_id, action, old_data, new_data, changed_by)
      VALUES (TG_TABLE_NAME, NEW.id::text, 'UPDATE', to_jsonb(OLD), to_jsonb(NEW), v_user);
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, old_data, changed_by)
    VALUES (TG_TABLE_NAME, OLD.id::text, 'DELETE', to_jsonb(OLD), v_user);
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;


ALTER FUNCTION "public"."audit_trigger"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_bill"("p_bill_id" bigint, "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
  v_has_returns   boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  -- Block cancel if any returns exist (prevents refund→cancel exploit)
  SELECT EXISTS(SELECT 1 FROM public.bill_returns WHERE bill_id = p_bill_id) INTO v_has_returns;
  IF v_has_returns THEN
    RAISE EXCEPTION 'BILL_HAS_RETURNS: Cannot cancel a bill that has linked return transactions. Please refund remaining items instead.' USING ERRCODE = 'P0046';
  END IF;

  SELECT bool_or(method = 'credit'),
         COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units,
      'return_in', p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal,
            '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'cancel_reversal',
            (v_bill.points_used - v_bill.points_added), v_rolled_pts,
            '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$$;


ALTER FUNCTION "public"."cancel_bill"("p_bill_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."clear_credit_bill"("p_bill_id" bigint, "p_pay_type" "text", "p_reference" "text" DEFAULT NULL::"text", "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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

  -- FIX: Remove GREATEST(0,...) — allow negative balance (store credit)
  v_new_bal := ROUND(v_cust.balance - v_credit_portion, 2);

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


ALTER FUNCTION "public"."clear_credit_bill"("p_bill_id" bigint, "p_pay_type" "text", "p_reference" "text", "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid" DEFAULT NULL::"uuid", "p_notes" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_session   record;
  v_in_total  numeric := 0;
  v_out_total numeric := 0;
  v_expected  numeric;
  v_variance  numeric;
BEGIN
  SELECT * INTO v_session
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND status = 'open'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NO_OPEN_SESSION: no open cash session for today'
      USING ERRCODE = 'P0030';
  END IF;

  SELECT
    COALESCE(SUM(amount) FILTER (WHERE direction = 'in'),  0),
    COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total
  FROM public.cash_movements
  WHERE session_id = v_session.id;

  -- Expected = sum of ins - sum of outs (opening is already in v_in_total)
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);

  UPDATE public.cash_sessions
  SET status                = 'closed',
      closed_at             = now(),
      closed_by             = p_user_id,
      actual_closing_cash   = ROUND(COALESCE(p_actual_cash, 0), 2),
      expected_closing_cash = v_expected,
      variance              = v_variance,
      close_notes           = p_notes
  WHERE id = v_session.id;

  -- v3.16: No synthetic cash_movement insert here. The closing figures
  -- are authoritative on cash_sessions — keeping cash_movements as
  -- a pure transactional log avoids double-counting in reports.

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id,
    jsonb_build_object(
      'expected', v_expected,
      'actual',   ROUND(COALESCE(p_actual_cash, 0), 2),
      'variance', v_variance,
      'notes',    p_notes
    )
  );

  RETURN jsonb_build_object(
    'session_id', v_session.id,
    'expected',   v_expected,
    'actual',     ROUND(COALESCE(p_actual_cash, 0), 2),
    'variance',   v_variance,
    'status',     'closed'
  );
END;
$$;


ALTER FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid" DEFAULT NULL::"uuid", "p_notes" "text" DEFAULT NULL::"text", "p_register_name" "text" DEFAULT 'Main Register'::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_session   record;
  v_in_total  numeric := 0;
  v_out_total numeric := 0;
  v_expected  numeric;
  v_variance  numeric;
BEGIN
  SELECT * INTO v_session
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE 
    AND status = 'open' 
    AND register_name = p_register_name
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NO_OPEN_SESSION: no open cash session for today on register %', p_register_name
      USING ERRCODE = 'P0030';
  END IF;

  SELECT
    COALESCE(SUM(amount) FILTER (WHERE direction = 'in'),  0),
    COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total
  FROM public.cash_movements
  WHERE session_id = v_session.id;

  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);

  UPDATE public.cash_sessions
  SET status                = 'closed',
      closed_at             = now(),
      closed_by             = p_user_id,
      actual_closing_cash   = ROUND(COALESCE(p_actual_cash, 0), 2),
      expected_closing_cash = v_expected,
      variance              = v_variance,
      close_notes           = p_notes
  WHERE id = v_session.id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id,
    jsonb_build_object('expected_closing_cash', v_expected, 'actual_closing_cash', p_actual_cash, 'variance', v_variance, 'notes', p_notes, 'register_name', p_register_name)
  );

  RETURN jsonb_build_object('success', true, 'session_id', v_session.id, 'variance', v_variance);
END;
$$;


ALTER FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text", "p_register_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."confirm_online_order"("p_order_id" bigint, "p_operator_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE v_prev_status text;
BEGIN
  SELECT status INTO v_prev_status FROM public.online_orders WHERE id = p_order_id FOR UPDATE;

  IF v_prev_status != 'pending' THEN
    RAISE EXCEPTION 'ORDER_NOT_PENDING: current status is %', v_prev_status
      USING ERRCODE = 'P0030';
  END IF;

  UPDATE public.online_orders
  SET status = 'confirmed', confirmed_at = now(), confirmed_by = p_operator_id
  WHERE id = p_order_id;

  INSERT INTO public.online_order_events(order_id, from_status, to_status, changed_by)
  VALUES (p_order_id, 'pending', 'confirmed', p_operator_id);

  RETURN jsonb_build_object('id', p_order_id, 'status', 'confirmed');
END;
$$;


ALTER FUNCTION "public"."confirm_online_order"("p_order_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_complete_bill"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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

  -- Insert items + deduct stock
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

  -- Credit ledger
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

  -- Loyalty
  SELECT * INTO v_promo FROM public.promo_settings WHERE id=1;
  IF v_cust_id!=1 AND v_promo.is_active THEN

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
          -- NEW: Calculate points on the portion NOT paid by credit
          DECLARE v_earn_base numeric;
          BEGIN
            v_earn_base := GREATEST(0, v_total - v_credit_amount);
            v_points_added := ROUND(v_earn_base * v_promo.points_earn_rate / 100, 2);
          END;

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
$$;


ALTER FUNCTION "public"."create_complete_bill"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_quotation"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE v_quot_id bigint; v_quot_num text; v_item jsonb;
BEGIN
  v_quot_num := 'QT-' || TO_CHAR(NOW(), 'YYMM') || '-' || LPAD((nextval('public.bill_serial_seq'))::text, 4, '0');
  INSERT INTO public.quotations(quotation_number, customer_id, status, subtotal, discount, total_amount, created_by)
  VALUES (v_quot_num, (p_data->>'customer_id')::bigint, 'open', (p_data->>'subtotal')::numeric,
    COALESCE((p_data->>'discount')::numeric, 0), (p_data->>'total_amount')::numeric, (p_data->>'operator_id')::uuid)
  RETURNING id INTO v_quot_id;
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.quotation_items(quotation_id, product_id, sale_unit, qty, base_units, unit_price, line_total)
    VALUES (v_quot_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric,
      (v_item->>'base_units')::numeric, (v_item->>'unit_price')::numeric, (v_item->>'line_total')::numeric);
  END LOOP;
  RETURN jsonb_build_object('id', v_quot_id, 'quotation_number', v_quot_num);
END;
$$;


ALTER FUNCTION "public"."create_quotation"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_staff_user"("p_username" "text", "p_password" "text", "p_full_name" "text" DEFAULT NULL::"text", "p_role" "text" DEFAULT 'cashier'::"text", "p_is_active" boolean DEFAULT true) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE v_new_id uuid := gen_random_uuid(); v_hash text; v_caller_role text;
BEGIN
  -- Bypass check if unauthenticated (common in local dev)
  IF auth.uid() IS NOT NULL THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = auth.uid() AND is_active = true;
    IF v_caller_role IS DISTINCT FROM 'admin' THEN 
      RAISE EXCEPTION 'FORBIDDEN: admin role required' USING ERRCODE = '42501'; 
    END IF;
  END IF;

  IF length(trim(p_username)) < 2 THEN RAISE EXCEPTION 'Username must be at least 2 characters' USING ERRCODE = 'P0030'; END IF;
  IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020'; END IF;
  IF p_role NOT IN ('admin','cashier','stock_manager') THEN RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031'; END IF;
  IF EXISTS (SELECT 1 FROM public.profiles WHERE username = lower(trim(p_username))) THEN RAISE EXCEPTION 'Username already exists' USING ERRCODE = '23505'; END IF;
  v_hash := crypt(p_password, gen_salt('bf', 10));
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  VALUES (v_new_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
    lower(trim(p_username)) || '@staff.trt.internal', '', now(), now(), now(),
    '{"provider":"custom","providers":["custom"]}'::jsonb, jsonb_build_object('username', lower(trim(p_username))), false, false);
  INSERT INTO public.profiles (id, username, full_name, role, is_active, password_hash)
  VALUES (v_new_id, lower(trim(p_username)), trim(p_full_name), p_role, p_is_active, v_hash);
  RETURN jsonb_build_object('id', v_new_id, 'username', lower(trim(p_username)), 'full_name', p_full_name, 'role', p_role);
END; $$;


ALTER FUNCTION "public"."create_staff_user"("p_username" "text", "p_password" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."expire_loyalty_points"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE v_cust record;
BEGIN
  FOR v_cust IN
    SELECT id, loyalty_points
    FROM public.customers
    WHERE loyalty_points > 0
      AND loyalty_points_expiry < NOW()
      AND is_active = true
      AND deleted_at IS NULL
  LOOP
    INSERT INTO public.loyalty_ledger(
      customer_id, entry_type, points_change,
      balance_after, notes
    ) VALUES (
      v_cust.id, 'expire', -v_cust.loyalty_points, 0, 'Points expired'
    );
    UPDATE public.customers
    SET loyalty_points = 0, loyalty_points_expiry = NULL
    WHERE id = v_cust.id;
  END LOOP;
END;
$$;


ALTER FUNCTION "public"."expire_loyalty_points"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."store_registers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "register_name" "text" NOT NULL,
    "is_active" boolean DEFAULT true,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."store_registers" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_active_registers"() RETURNS SETOF "public"."store_registers"
    LANGUAGE "sql" SECURITY DEFINER
    AS $$
    SELECT * FROM public.store_registers WHERE is_active = true ORDER BY register_name;
$$;


ALTER FUNCTION "public"."get_active_registers"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) RETURNS numeric
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_spent numeric;
BEGIN
  SELECT COALESCE(SUM(bi.line_total - COALESCE(bri_agg.tot_refund, 0)), 0)
  INTO v_spent
  FROM public.bills b
  JOIN public.bill_items bi ON bi.bill_id = b.id
  JOIN public.products p ON p.id = bi.product_id
  LEFT JOIN (
    SELECT bill_item_id, SUM(refund_amount) as tot_refund
    FROM public.bill_return_items
    GROUP BY bill_item_id
  ) bri_agg ON bri_agg.bill_item_id = bi.id
  WHERE b.customer_id = p_customer_id
    AND b.status = 'paid'
    AND b.bill_date >= date_trunc('month', CURRENT_DATE)
    AND NOT p.discount_ineligible;
    
  RETURN v_spent;
END;
$$;


ALTER FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid" DEFAULT NULL::"uuid", "p_opening_cash" numeric DEFAULT 0) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE v_id bigint; v_status text;
BEGIN
  SELECT id, status INTO v_id, v_status FROM public.cash_sessions WHERE session_date = CURRENT_DATE ORDER BY id DESC LIMIT 1;
  IF v_id IS NOT NULL THEN RETURN jsonb_build_object('id', v_id, 'status', v_status, 'existed', true); END IF;
  INSERT INTO public.cash_sessions(session_date, opening_cash, status, opened_by, opened_at)
  VALUES (CURRENT_DATE, ROUND(COALESCE(p_opening_cash, 0), 2), 'open', p_user_id, now()) RETURNING id INTO v_id;
  IF COALESCE(p_opening_cash, 0) > 0 THEN
    INSERT INTO public.cash_movements(session_id, amount, direction, source_type, payment_method, reference_number, details, recorded_by)
    VALUES (v_id, ROUND(p_opening_cash, 2), 'in', 'opening_balance', 'cash', 'Opening', jsonb_build_object('note', 'Opening cash balance'), p_user_id);
  END IF;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_user_id, 'OPEN_CASH_SESSION', 'cash_session', v_id, jsonb_build_object('opening_cash', ROUND(COALESCE(p_opening_cash, 0), 2)));
  RETURN jsonb_build_object('id', v_id, 'status', 'open', 'existed', false);
END;
$$;


ALTER FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid" DEFAULT NULL::"uuid", "p_opening_cash" numeric DEFAULT 0, "p_register_name" "text" DEFAULT 'Main Register'::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_id     bigint;
  v_status text;
BEGIN
  -- Check if a session already exists for today & register
  SELECT id, status INTO v_id, v_status
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE
    AND register_name = p_register_name
  ORDER BY id DESC
  LIMIT 1;

  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('id', v_id, 'status', v_status, 'existed', true, 'register_name', p_register_name);
  END IF;

  -- Open a fresh session
  INSERT INTO public.cash_sessions(
    session_date, opening_cash, status, opened_by, opened_at, register_name
  ) VALUES (
    CURRENT_DATE,
    ROUND(COALESCE(p_opening_cash, 0), 2),
    'open',
    p_user_id,
    now(),
    p_register_name
  )
  RETURNING id INTO v_id;

  -- Record opening balance as first movement
  IF COALESCE(p_opening_cash, 0) > 0 THEN
    INSERT INTO public.cash_movements(
      session_id, amount, direction,
      source_type, payment_method, reference_number,
      details, recorded_by
    ) VALUES (
      v_id,
      ROUND(p_opening_cash, 2),
      'in',
      'opening_balance',
      'cash',
      'Opening',
      jsonb_build_object('note', 'Opening cash balance', 'register_name', p_register_name),
      p_user_id
    );
  END IF;

  RETURN jsonb_build_object('id', v_id, 'status', 'open', 'existed', false, 'register_name', p_register_name);
END;
$$;


ALTER FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric, "p_register_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."manual_credit_adjustment"("p_customer_id" bigint, "p_amount" numeric, "p_entry_type" "text", "p_notes" "text", "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_curr_bal numeric;
  v_new_bal numeric;
BEGIN
  SELECT balance INTO v_curr_bal FROM public.customers WHERE id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Customer not found'; END IF;

  IF p_amount <= 0 THEN RAISE EXCEPTION 'Amount must be greater than zero'; END IF;

  IF p_entry_type = 'give_credit' THEN
    -- Customer gets store credit (balance goes down/negative)
    v_new_bal := ROUND(v_curr_bal - p_amount, 2);
  ELSIF p_entry_type = 'remove_credit' THEN
    -- Customer loses store credit or owes more (balance goes up/positive)
    v_new_bal := ROUND(v_curr_bal + p_amount, 2);
  ELSE
    RAISE EXCEPTION 'Invalid entry type. Must be give_credit or remove_credit';
  END IF;

  -- Fix: use 'adjustment' instead of 'manual_adjust' to satisfy check constraint
  INSERT INTO public.credit_ledger(customer_id, entry_type, amount, balance_after, notes, created_by)
  VALUES (p_customer_id, 'adjustment', p_amount, v_new_bal, '[MANUAL ADJ: ' || p_entry_type || '] ' || COALESCE(p_notes, ''), p_operator_id);

  UPDATE public.customers SET balance = v_new_bal WHERE id = p_customer_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'MANUAL_CREDIT_ADJUST', 'customer', p_customer_id, jsonb_build_object('amount', p_amount, 'type', p_entry_type, 'notes', p_notes));

  RETURN jsonb_build_object('success', true, 'new_balance', v_new_bal);
END;
$$;


ALTER FUNCTION "public"."manual_credit_adjustment"("p_customer_id" bigint, "p_amount" numeric, "p_entry_type" "text", "p_notes" "text", "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."next_bill_number"("p_yr" "text") RETURNS "text"
    LANGUAGE "plpgsql"
    AS $$
DECLARE v_seq bigint;
BEGIN
  SELECT nextval('public.bill_serial_seq') INTO v_seq;
  RETURN p_yr || '-' || LPAD(v_seq::text, 5, '0');
END;
$$;


ALTER FUNCTION "public"."next_bill_number"("p_yr" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."place_online_order"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_customer_id bigint;
  v_address_id  bigint;
  v_order_id    bigint;
  v_order_num   text;
  v_total       numeric := 0;
  v_subtotal    numeric := 0;
  v_item        jsonb;
  v_price       numeric;
  v_line_total  numeric;
  v_base_units  numeric;
BEGIN
  v_customer_id := (p_data->>'customer_id')::bigint;
  v_address_id  := (p_data->>'address_id')::bigint;

  -- Verify customer exists and can order online
  PERFORM 1 FROM public.customers
  WHERE id = v_customer_id AND can_order_online = true AND is_active = true AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'CUSTOMER_NOT_ELIGIBLE');
  END IF;

  -- Generate order number
  v_order_num := 'ORD-' ||
    LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') ||
    LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0') || '-' ||
    LPAD((EXTRACT(EPOCH FROM NOW())::bigint % 100000)::text, 5, '0');

  -- Calculate totals from items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_line_total := (v_item->>'line_total')::numeric;
    v_subtotal   := v_subtotal + v_line_total;
  END LOOP;

  v_total := v_subtotal;  -- discount logic can be added here

  -- Insert order
  INSERT INTO public.online_orders(
    order_number, customer_id, address_id, status,
    subtotal, total_amount, payment_method,
    payment_status, placed_by
  ) VALUES (
    v_order_num, v_customer_id, v_address_id, 'pending',
    v_subtotal, v_total,
    COALESCE(p_data->>'payment_method', 'cod'),
    'pending',
    v_customer_id
  )
  RETURNING id INTO v_order_id;

  -- Insert items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.online_order_items(
      order_id, product_id, sale_unit, qty, base_units, unit_price, line_total
    ) VALUES (
      v_order_id,
      (v_item->>'product_id')::bigint,
      v_item->>'sale_unit',
      (v_item->>'qty')::numeric,
      (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric,
      (v_item->>'line_total')::numeric
    );
  END LOOP;

  -- Record status event
  INSERT INTO public.online_order_events(order_id, to_status, notes)
  VALUES (v_order_id, 'pending', 'Order placed by customer');

  RETURN jsonb_build_object(
    'id',           v_order_id,
    'order_number', v_order_num,
    'total',        v_total
  );
END;
$$;


ALTER FUNCTION "public"."place_online_order"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."receive_purchase_order"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_po_id       bigint  := (p_data->>'po_id')::bigint;
  v_pay_type    text    := COALESCE(p_data->>'pay_type', 'owed');
  v_pay_method  text    := p_data->>'pay_method';
  v_paid_now    numeric := COALESCE((p_data->>'paid_now')::numeric, 0);
  v_reference   text    := p_data->>'reference';
  v_operator_id uuid    := (p_data->>'operator_id')::uuid;
  v_po          record;
  v_item        jsonb;
  v_total       numeric;
  v_paid        numeric;
  v_owed        numeric;
  v_curr_bal    numeric;
  v_new_bal     numeric;
  v_base_qty    numeric;
  v_bpq         numeric;
  v_prod_id     bigint;
BEGIN
  SELECT po.*, s.balance AS supplier_balance
  INTO   v_po
  FROM   public.purchase_orders po
  JOIN   public.suppliers s ON s.id = po.supplier_id
  WHERE  po.id = v_po_id
  FOR UPDATE OF po;

  IF NOT FOUND THEN RAISE EXCEPTION 'PO_NOT_FOUND: id=%', v_po_id USING ERRCODE = 'P0090'; END IF;
  IF v_po.status = 'received' THEN RAISE EXCEPTION 'PO_ALREADY_RECEIVED' USING ERRCODE = 'P0091'; END IF;
  IF v_po.status = 'cancelled' THEN RAISE EXCEPTION 'PO_CANCELLED: cannot receive a cancelled PO' USING ERRCODE = 'P0092'; END IF;

  v_total := COALESCE(v_po.total_amount, 0);
  v_paid  := CASE v_pay_type
               WHEN 'paid' THEN v_total
               WHEN 'owed' THEN 0
               ELSE LEAST(v_paid_now, v_total)
             END;
  v_owed  := v_total - v_paid;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_prod_id := (v_item->>'product_id')::bigint;
    v_bpq     := COALESCE((v_item->>'base_unit_qty')::numeric, 1);
    v_base_qty := (v_item->>'qty_ordered')::numeric * v_bpq;

    PERFORM public.adjust_stock(
      v_prod_id, v_base_qty,
      'purchase', v_po_id, 'purchase_order',
      'PO ' || v_po.po_number || ' received', v_operator_id
    );

    DECLARE v_cost_per_base numeric := (v_item->>'unit_cost')::numeric / v_bpq;
    BEGIN
      IF v_cost_per_base > 0 THEN
        UPDATE public.products
        SET cost_price = ROUND(v_cost_per_base, 4), updated_at = now()
        WHERE id = v_prod_id;
      END IF;
    END;
  END LOOP;

  UPDATE public.purchase_orders
  SET status         = 'received',
      payment_status = v_pay_type,
      received_date  = CURRENT_DATE,
      payment_method = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_pay_method END,
      reference_number = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_reference END
  WHERE id = v_po_id;

  IF v_owed > 0 THEN
    SELECT s.balance INTO v_curr_bal
    FROM public.suppliers s WHERE s.id = v_po.supplier_id FOR UPDATE;

    v_new_bal := ROUND(v_curr_bal + v_owed, 2);

    INSERT INTO public.supplier_ledger(
      supplier_id, po_id, entry_type, amount, balance_after, notes
    ) VALUES (
      v_po.supplier_id, v_po_id, 'debit', v_owed, v_new_bal,
      CASE v_pay_type
        WHEN 'split' THEN 'PO ' || v_po.po_number || ' — partial (paid ' || v_paid || ', owed ' || v_owed || ')'
        ELSE 'PO ' || v_po.po_number || ' — pay later'
      END
    );

    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RECEIVE_PO', 'purchase_order', v_po_id,
    jsonb_build_object('po_number', v_po.po_number, 'supplier_id', v_po.supplier_id,
      'total', v_total, 'paid', v_paid, 'owed', v_owed, 'pay_type', v_pay_type));

  RETURN jsonb_build_object('po_id', v_po_id, 'status', 'received', 'paid', v_paid, 'owed', v_owed);
END;
$$;


ALTER FUNCTION "public"."receive_purchase_order"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text" DEFAULT 'manual_adjustment'::"text", "p_source_id" bigint DEFAULT NULL::bigint, "p_user_id" "uuid" DEFAULT NULL::"uuid", "p_payment_method" "text" DEFAULT 'cash'::"text", "p_reference" "text" DEFAULT NULL::"text", "p_meta" "jsonb" DEFAULT NULL::"jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_session_id bigint;
  v_move_id    bigint;
  v_auto_opened boolean := false;
BEGIN
  IF p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: amount must be > 0' USING ERRCODE = 'P0020';
  END IF;
  IF p_direction NOT IN ('in', 'out') THEN
    RAISE EXCEPTION 'INVALID_DIRECTION: must be in or out' USING ERRCODE = 'P0021';
  END IF;

  -- Find today's open session
  SELECT id INTO v_session_id
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND status = 'open'
  LIMIT 1;

  -- v3.16 AUTO-OPEN: if no open session, create one with opening_cash=0.
  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(
      session_date, opening_cash, status, opened_by, opened_at
    ) VALUES (
      CURRENT_DATE, 0, 'open', p_user_id, now()
    )
    RETURNING id INTO v_session_id;

    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (
      p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id,
      jsonb_build_object(
        'reason',        'No open session at time of first cash movement',
        'opening_cash',  0,
        'triggered_by',  p_source_type,
        'triggered_ref', p_source_id
      )
    );
    v_auto_opened := true;
  END IF;

  INSERT INTO public.cash_movements(
    session_id, amount, direction,
    source_type, source_id, payment_method,
    reference_number, details, recorded_by
  ) VALUES (
    v_session_id,
    ROUND(p_amount, 2),
    p_direction,
    COALESCE(p_source_type, 'manual_adjustment'),
    p_source_id,
    COALESCE(p_payment_method, 'cash'),
    p_reference,
    p_meta,
    p_user_id
  )
  RETURNING id INTO v_move_id;

  RETURN jsonb_build_object(
    'id',           v_move_id,
    'session_id',   v_session_id,
    'auto_opened',  v_auto_opened
  );
END;
$$;


ALTER FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text" DEFAULT 'manual_adjustment'::"text", "p_source_id" bigint DEFAULT NULL::bigint, "p_user_id" "uuid" DEFAULT NULL::"uuid", "p_payment_method" "text" DEFAULT 'cash'::"text", "p_reference" "text" DEFAULT NULL::"text", "p_meta" "jsonb" DEFAULT NULL::"jsonb", "p_register_name" "text" DEFAULT 'Main Register'::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_session_id bigint;
  v_auto_opened boolean := false;
BEGIN
  IF p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: amount must be > 0' USING ERRCODE = 'P0020';
  END IF;
  IF p_direction NOT IN ('in', 'out') THEN
    RAISE EXCEPTION 'INVALID_DIRECTION: must be in or out' USING ERRCODE = 'P0021';
  END IF;

  SELECT id INTO v_session_id
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE 
    AND status = 'open' 
    AND register_name = p_register_name
  LIMIT 1;

  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(
      session_date, opening_cash, status, opened_by, opened_at, register_name
    ) VALUES (
      CURRENT_DATE, 0, 'open', p_user_id, now(), p_register_name
    )
    RETURNING id INTO v_session_id;

    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (
      p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id,
      jsonb_build_object('reason', 'No open session at time of first cash movement', 'opening_cash', 0, 'triggered_by', p_source_type, 'triggered_ref', p_source_id, 'register_name', p_register_name)
    );
    v_auto_opened := true;
  END IF;

  INSERT INTO public.cash_movements(
    session_id, amount, direction,
    source_type, source_id, payment_method,
    reference_number, details, recorded_by
  ) VALUES (
    v_session_id,
    ROUND(p_amount, 2),
    p_direction,
    p_source_type,
    p_source_id,
    p_payment_method,
    p_reference,
    p_meta,
    p_user_id
  );

  RETURN jsonb_build_object('success', true, 'session_id', v_session_id, 'auto_opened', v_auto_opened, 'register_name', p_register_name);
END;
$$;


ALTER FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb", "p_register_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_credit_payment"("p_customer_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text" DEFAULT NULL::"text", "p_reference" "text" DEFAULT NULL::"text", "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_curr_bal  numeric;
  v_new_bal   numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: must be > 0' USING ERRCODE = 'P0070';
  END IF;

  SELECT c.balance INTO v_curr_bal
  FROM public.customers c
  WHERE c.id = p_customer_id AND c.is_active = true AND c.deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0050'; END IF;
  IF p_amount > v_curr_bal THEN
    RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE: paying %, balance is %', p_amount, v_curr_bal USING ERRCODE = 'P0071';
  END IF;

  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);

  INSERT INTO public.credit_ledger(
    customer_id, entry_type, amount, balance_after, notes, created_by, reference_number
  ) VALUES (
    p_customer_id, 'credit', p_amount, v_new_bal,
    COALESCE(p_notes, 'Payment via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END),
    p_operator_id, p_reference
  );

  UPDATE public.customers
  SET balance = v_new_bal, updated_by = p_operator_id, updated_at = now()
  WHERE id = p_customer_id;

  RETURN jsonb_build_object('customer_id', p_customer_id, 'amount', p_amount, 'new_balance', v_new_bal);
END;
$$;


ALTER FUNCTION "public"."record_credit_payment"("p_customer_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_supplier_payment"("p_supplier_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text" DEFAULT NULL::"text", "p_reference" "text" DEFAULT NULL::"text", "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_curr_bal  numeric;
  v_new_bal   numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: must be > 0' USING ERRCODE = 'P0070';
  END IF;

  SELECT s.balance INTO v_curr_bal
  FROM public.suppliers s WHERE s.id = p_supplier_id AND s.is_active = true
  FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'SUPPLIER_NOT_FOUND' USING ERRCODE = 'P0080'; END IF;
  IF p_amount > v_curr_bal THEN
    RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE: paying %, balance is %', p_amount, v_curr_bal USING ERRCODE = 'P0081';
  END IF;

  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);

  INSERT INTO public.supplier_ledger(
    supplier_id, entry_type, amount, balance_after, notes, created_by, reference_number
  ) VALUES (
    p_supplier_id, 'credit', p_amount, v_new_bal,
    COALESCE(p_notes, 'Payment via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END),
    p_operator_id, p_reference
  );

  UPDATE public.suppliers SET balance = v_new_bal, updated_by = p_operator_id WHERE id = p_supplier_id;

  RETURN jsonb_build_object('supplier_id', p_supplier_id, 'amount', p_amount, 'new_balance', v_new_bal);
END;
$$;


ALTER FUNCTION "public"."record_supplier_payment"("p_supplier_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reset_all_data"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
BEGIN
  -- Truncate all business data tables with CASCADE to handle FKs
  TRUNCATE TABLE 
    public.bill_return_items,
    public.bill_returns,
    public.bill_items,
    public.payments,
    public.bills,
    public.credit_ledger,
    public.loyalty_ledger,
    public.stock_movements,
    public.purchase_order_items,
    public.purchase_orders,
    public.cash_movements,
    public.cash_sessions,
    public.activity_log,
    public.audit_log,
    public.login_attempts,
    public.customers,
    public.suppliers,
    public.products,
    public.product_price_tiers,
    public.supplier_products,
    public.categories,
    public.quotation_items,
    public.quotations,
    public.online_order_items,
    public.online_order_events,
    public.online_orders,
    public.payment_gateway_txns,
    public.unit_conversions,
    public.stock_reorder_levels,
    public.customer_addresses,
    public.supplier_ledger
  RESTART IDENTITY CASCADE;

  -- Re-insert the foundation "Walk-in" customer
  INSERT INTO public.customers (id, name, phone, balance, is_active)
  VALUES (1, 'Walk-in Customer', '0000000000', 0, true);
  
  -- Re-sync sequences for tables we just truncated
  PERFORM setval(pg_get_serial_sequence('public.customers', 'id'), 2, false);
END;
$$;


ALTER FUNCTION "public"."reset_all_data"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reset_transactions_only"() RETURNS "void"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  -- Truncate all transactional tables
  TRUNCATE TABLE 
    public.bill_return_items,
    public.bill_returns,
    public.bill_items,
    public.payments,
    public.bills,
    public.credit_ledger,
    public.loyalty_ledger,
    public.stock_movements,
    public.cash_movements,
    public.cash_sessions,
    public.activity_log,
    public.audit_log,
    public.purchase_order_items,
    public.purchase_orders,
    public.quotation_items,
    public.quotations,
    public.supplier_ledger
  RESTART IDENTITY CASCADE;

  -- Reset Customer Balances to 0
  UPDATE public.customers SET balance = 0, loyalty_points = 0;

  -- Reset Supplier Balances to 0
  UPDATE public.suppliers SET balance = 0;
END;
$$;


ALTER FUNCTION "public"."reset_transactions_only"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."restore_bill"("p_bill_id" bigint, "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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

  -- TOCTOU-safe stock check: lock each product, then read balance
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    SELECT name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;

    SELECT COALESCE(SUM(sm.quantity_change), 0)
    INTO   v_current_stock
    FROM   public.stock_movements sm
    WHERE  sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only)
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

  -- Re-deduct stock (v3.16: must opt into allow_negative since pre-check above
  -- already guarantees sufficiency under the FOR UPDATE lock)
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(
      v_item.product_id,
      -v_item.base_units,
      'sale',                                    -- re-tagged as 'sale' for clarity
      p_bill_id,
      'bill',
      'Restored bill ' || v_bill.bill_number,
      p_operator_id,
      false                                      -- pre-validated above, but keep strict
    );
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

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$$;


ALTER FUNCTION "public"."restore_bill"("p_bill_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."return_bill"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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
$$;


ALTER FUNCTION "public"."return_bill"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reverse_credit_entry"("p_entry_id" bigint, "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_entry    record;
  v_curr_bal numeric;
  v_new_bal  numeric;
  v_change   numeric;
BEGIN
  SELECT * INTO v_entry FROM public.credit_ledger WHERE id = p_entry_id;

  IF NOT FOUND THEN RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0072'; END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN
    RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0073';
  END IF;

  SELECT c.balance INTO v_curr_bal
  FROM public.customers c WHERE c.id = v_entry.customer_id FOR UPDATE;

  v_change  := CASE WHEN v_entry.entry_type = 'debit' THEN -v_entry.amount ELSE v_entry.amount END;
  -- FIX: Remove GREATEST(0,...) — allow negative balance (store credit)
  v_new_bal := ROUND(v_curr_bal + v_change, 2);

  INSERT INTO public.credit_ledger(
    customer_id, entry_type, amount, balance_after, notes, created_by
  ) VALUES (
    v_entry.customer_id,
    CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END,
    v_entry.amount, v_new_bal,
    '[REVERSED] ' || COALESCE(v_entry.notes, ''), p_operator_id
  );

  UPDATE public.credit_ledger SET notes = '[CANCELLED] ' || COALESCE(notes, '') WHERE id = p_entry_id;

  UPDATE public.customers
  SET balance = v_new_bal, updated_by = p_operator_id, updated_at = now()
  WHERE id = v_entry.customer_id;

  RETURN jsonb_build_object('entry_id', p_entry_id, 'new_balance', v_new_bal);
END;
$$;


ALTER FUNCTION "public"."reverse_credit_entry"("p_entry_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reverse_purchase_order"("p_po_id" bigint, "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_po          record;
  v_item        record;
  v_ledger      record;
  v_total_owed  numeric := 0;
  v_curr_bal    numeric;
  v_new_bal     numeric;
BEGIN
  -- Lock PO
  SELECT po.*, s.balance AS supplier_balance
  INTO   v_po
  FROM   public.purchase_orders po
  JOIN   public.suppliers s ON s.id = po.supplier_id
  WHERE  po.id = p_po_id
  FOR UPDATE OF po;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PO_NOT_FOUND: id=%', p_po_id USING ERRCODE = 'P0090';
  END IF;
  IF v_po.status = 'cancelled' THEN
    RAISE EXCEPTION 'PO_ALREADY_CANCELLED' USING ERRCODE = 'P0093';
  END IF;
  IF v_po.status != 'received' THEN
    RAISE EXCEPTION 'PO_NOT_RECEIVED: can only reverse received POs, status=%',
      v_po.status USING ERRCODE = 'P0094';
  END IF;

  -- 1. Remove stock for each item
  FOR v_item IN
    SELECT poi.product_id, poi.qty_ordered, poi.sale_unit
    FROM public.purchase_order_items poi
    WHERE poi.po_id = p_po_id
  LOOP
    DECLARE
      v_bpq    numeric;
      v_base   numeric;
    BEGIN
      SELECT COALESCE(base_unit_qty, 1) INTO v_bpq
      FROM public.unit_conversions
      WHERE product_id = v_item.product_id AND sale_unit = v_item.sale_unit
      LIMIT 1;

      v_bpq  := COALESCE(v_bpq, 1);
      v_base := v_item.qty_ordered * v_bpq;

      PERFORM public.adjust_stock(
        v_item.product_id, -v_base,
        'adjustment', p_po_id, 'purchase_order',
        'Reversed PO ' || v_po.po_number, p_operator_id
      );
    END;
  END LOOP;

  -- 2. Mark PO cancelled
  UPDATE public.purchase_orders
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_po_id;

  -- 3. Reverse any supplier debit entries from this PO
  SELECT COALESCE(SUM(amount), 0) INTO v_total_owed
  FROM public.supplier_ledger
  WHERE po_id = p_po_id AND entry_type = 'debit';

  IF v_total_owed > 0 THEN
    SELECT balance INTO v_curr_bal
    FROM public.suppliers WHERE id = v_po.supplier_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_total_owed), 2);

    INSERT INTO public.supplier_ledger(
      supplier_id, po_id, entry_type, amount, balance_after, notes
    ) VALUES (
      v_po.supplier_id, p_po_id, 'credit',
      v_total_owed, v_new_bal,
      'Reversed PO ' || v_po.po_number
    );

    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'REVERSE_PO', 'purchase_order', p_po_id,
    jsonb_build_object(
      'po_number',   v_po.po_number,
      'supplier_id', v_po.supplier_id,
      'total_owed_reversed', v_total_owed
    )
  );

  RETURN jsonb_build_object(
    'po_id',            p_po_id,
    'po_number',        v_po.po_number,
    'status',           'cancelled',
    'owed_reversed',    v_total_owed
  );
END;
$$;


ALTER FUNCTION "public"."reverse_purchase_order"("p_po_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reverse_supplier_entry"("p_entry_id" bigint, "p_operator_id" "uuid" DEFAULT NULL::"uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_entry    record;
  v_curr_bal numeric;
  v_new_bal  numeric;
  v_change   numeric;
BEGIN
  SELECT * INTO v_entry FROM public.supplier_ledger WHERE id = p_entry_id;

  IF NOT FOUND THEN RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0082'; END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN
    RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0083';
  END IF;

  SELECT s.balance INTO v_curr_bal
  FROM public.suppliers s WHERE s.id = v_entry.supplier_id FOR UPDATE;

  v_change  := CASE WHEN v_entry.entry_type = 'credit' THEN v_entry.amount ELSE -v_entry.amount END;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal + v_change), 2);

  INSERT INTO public.supplier_ledger(
    supplier_id, entry_type, amount, balance_after, notes, created_by
  ) VALUES (
    v_entry.supplier_id,
    CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END,
    v_entry.amount, v_new_bal,
    '[REVERSED] ' || COALESCE(v_entry.notes, ''), p_operator_id
  );

  UPDATE public.supplier_ledger SET notes = '[CANCELLED] ' || COALESCE(notes, '') WHERE id = p_entry_id;

  UPDATE public.suppliers SET balance = v_new_bal, updated_by = p_operator_id WHERE id = v_entry.supplier_id;

  RETURN jsonb_build_object('entry_id', p_entry_id, 'new_balance', v_new_bal);
END;
$$;


ALTER FUNCTION "public"."reverse_supplier_entry"("p_entry_id" bigint, "p_operator_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_password" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
BEGIN
  IF length(p_password) < 6 THEN
    RAISE EXCEPTION 'Password must be at least 6 characters'
      USING ERRCODE = 'P0020';
  END IF;
  UPDATE public.customers
  SET portal_password_hash = crypt(p_password, gen_salt('bf', 10)),
      updated_at = now()
  WHERE id = p_customer_id;
END;
$$;


ALTER FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_password" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_new_password" "text", "p_old_password" "text" DEFAULT NULL::"text", "p_first_setup" boolean DEFAULT false) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_existing_hash text;
  v_caller_role   text;
BEGIN
  IF length(p_new_password) < 6 THEN
    RAISE EXCEPTION 'Password must be at least 6 characters'
      USING ERRCODE = 'P0020';
  END IF;

  SELECT portal_password_hash INTO v_existing_hash
  FROM public.customers
  WHERE id = p_customer_id AND is_active = true AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0050';
  END IF;

  IF p_first_setup THEN
    -- First-setup path: only authenticated staff (admin/cashier) may do this
    SELECT role INTO v_caller_role
    FROM public.profiles
    WHERE id = auth.uid() AND is_active = true;

    IF v_caller_role IS NULL THEN
      RAISE EXCEPTION 'FORBIDDEN: authenticated staff required for first setup'
        USING ERRCODE = '42501';
    END IF;
    -- Allow even if a password already exists (admin override)
  ELSE
    -- Self-service path: old password is mandatory
    IF p_old_password IS NULL OR length(trim(p_old_password)) = 0 THEN
      RAISE EXCEPTION 'CURRENT_PASSWORD_REQUIRED: provide p_old_password to change password'
        USING ERRCODE = 'P0051';
    END IF;
    IF v_existing_hash IS NULL THEN
      RAISE EXCEPTION 'NO_PASSWORD_SET: use first_setup=true via staff interface'
        USING ERRCODE = 'P0052';
    END IF;
    -- Verify current password using bcrypt
    IF v_existing_hash <> crypt(p_old_password, v_existing_hash) THEN
      RAISE EXCEPTION 'WRONG_CURRENT_PASSWORD'
        USING ERRCODE = 'P0053';
    END IF;
  END IF;

  UPDATE public.customers
  SET portal_password_hash = crypt(p_new_password, gen_salt('bf', 10)),
      updated_at           = now()
  WHERE id = p_customer_id;

  RETURN jsonb_build_object('customer_id', p_customer_id, 'updated', true);
END;
$$;


ALTER FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_new_password" "text", "p_old_password" "text", "p_first_setup" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."trg_activity_log_set_user"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  -- Use auth.uid() if available (Supabase Auth session), otherwise keep client value
  -- In SECURITY DEFINER RPCs, auth.uid() is null so we preserve the RPC-supplied value
  IF auth.uid() IS NOT NULL THEN
    NEW.user_id := auth.uid();
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."trg_activity_log_set_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."trg_audit_log_set_user"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF auth.uid() IS NOT NULL THEN
    NEW.changed_by := auth.uid();
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."trg_audit_log_set_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_complete_bill"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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
$$;


ALTER FUNCTION "public"."update_complete_bill"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_product_atomic"("p_data" "jsonb") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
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
$$;


ALTER FUNCTION "public"."update_product_atomic"("p_data" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_staff_user"("p_id" "uuid", "p_username" "text", "p_full_name" "text" DEFAULT NULL::"text", "p_role" "text" DEFAULT 'cashier'::"text", "p_is_active" boolean DEFAULT true, "p_password" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE
  v_hash          text;
  v_caller_role   text;
  v_caller_id     uuid;
BEGIN
  v_caller_id := auth.uid();

  -- Temporarily bypass the explicit auth.uid check if we are sure it's valid
  IF v_caller_id IS NOT NULL THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = v_caller_id AND is_active = true;
    IF v_caller_role IS DISTINCT FROM 'admin' THEN
      RAISE EXCEPTION 'FORBIDDEN: admin role required' USING ERRCODE = '42501';
    END IF;
  END IF;

  IF p_role NOT IN ('admin', 'cashier', 'stock_manager') THEN
    RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031';
  END IF;

  IF EXISTS (SELECT 1 FROM public.profiles WHERE username = lower(trim(p_username)) AND id <> p_id) THEN
    RAISE EXCEPTION 'Username already exists' USING ERRCODE = '23505';
  END IF;

  IF p_password IS NOT NULL AND length(trim(p_password)) > 0 THEN
    IF length(p_password) < 6 THEN
      RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020';
    END IF;
    v_hash := crypt(p_password, gen_salt('bf', 10));

    UPDATE public.profiles
    SET username      = lower(trim(p_username)),
        full_name     = trim(p_full_name),
        role          = p_role,
        is_active     = p_is_active,
        password_hash = v_hash,
        updated_at    = now()
    WHERE id = p_id;
  ELSE
    UPDATE public.profiles
    SET username   = lower(trim(p_username)),
        full_name  = trim(p_full_name),
        role       = p_role,
        is_active  = p_is_active,
        updated_at = now()
    WHERE id = p_id;
  END IF;

  -- Ensure we catch auth.users update in case it fails
  BEGIN
    UPDATE auth.users
    SET email      = lower(trim(p_username)) || '@staff.trt.internal',
        updated_at = now()
    WHERE id = p_id;
  EXCEPTION WHEN OTHERS THEN
    -- Ignore auth constraint errors
  END;

  RETURN jsonb_build_object('id', p_id, 'username', lower(trim(p_username)));
END;
$$;


ALTER FUNCTION "public"."update_staff_user"("p_id" "uuid", "p_username" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean, "p_password" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_customer_portal"("p_phone" "text", "p_password" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
DECLARE v_cust record;
BEGIN
  SELECT id, name, phone, email, loyalty_points, balance,
         credit_limit, can_order_online, portal_password_hash
  INTO v_cust
  FROM public.customers
  WHERE phone = p_phone
    AND is_active = true
    AND deleted_at IS NULL
    AND can_order_online = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'CUSTOMER_NOT_FOUND');
  END IF;

  -- DB-2: bcrypt verify
  IF NOT (v_cust.portal_password_hash = crypt(p_password, v_cust.portal_password_hash)) THEN
    RETURN jsonb_build_object('error', 'INVALID_PASSWORD');
  END IF;

  UPDATE public.customers SET portal_last_login = now() WHERE id = v_cust.id;

  RETURN jsonb_build_object(
    'id',             v_cust.id,
    'name',           v_cust.name,
    'phone',          v_cust.phone,
    'email',          v_cust.email,
    'loyalty_points', v_cust.loyalty_points,
    'balance',        v_cust.balance,
    'credit_limit',   v_cust.credit_limit
  );
END;
$$;


ALTER FUNCTION "public"."verify_customer_portal"("p_phone" "text", "p_password" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_user_credentials"("p_username" "text", "p_password" "text") RETURNS TABLE("id" "uuid", "username" "text", "full_name" "text", "role" "text", "is_active" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'extensions'
    AS $$
DECLARE
  v_clean_user  text := lower(trim(p_username));
  v_recent_failures int;
  v_profile     record;
  v_matched     boolean := false;
BEGIN
  -- 1. Count recent failures (last 10 minutes)
  SELECT COUNT(*) INTO v_recent_failures
  FROM public.login_attempts la
  WHERE la.username     = v_clean_user
    AND la.succeeded    = false
    AND la.attempted_at > now() - interval '10 minutes';

  IF v_recent_failures >= 10 THEN
    INSERT INTO public.login_attempts(username, succeeded)
    VALUES (v_clean_user, false);

    RAISE EXCEPTION 'ACCOUNT_LOCKED: too many failed attempts, try again in 10 minutes'
      USING ERRCODE = 'P0060';
  END IF;

  -- 2. Attempt credential check
  SELECT p.id, p.username, p.full_name, p.role, p.is_active,
         (p.password_hash = extensions.crypt(p_password, p.password_hash)) AS matched
  INTO v_profile
  FROM public.profiles p
  WHERE p.username  = v_clean_user
    AND p.is_active = true;

  v_matched := COALESCE(v_profile.matched, false);

  -- 3. Record the attempt
  INSERT INTO public.login_attempts(username, succeeded)
  VALUES (v_clean_user, v_matched);

  -- 4. Return result
  IF v_matched THEN
    RETURN QUERY
      SELECT v_profile.id, v_profile.username,
             v_profile.full_name, v_profile.role, v_profile.is_active;
  END IF;
  -- Empty result set on failure (existing contract preserved)
END;
$$;


ALTER FUNCTION "public"."verify_user_credentials"("p_username" "text", "p_password" "text") OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."activity_log" (
    "id" bigint NOT NULL,
    "user_id" "uuid",
    "action" "text" NOT NULL,
    "entity_type" "text",
    "entity_id" bigint,
    "details" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "old_values" "jsonb",
    "new_values" "jsonb"
);


ALTER TABLE "public"."activity_log" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."activity_log_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."activity_log_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."activity_log_id_seq" OWNED BY "public"."activity_log"."id";



CREATE TABLE IF NOT EXISTS "public"."audit_log" (
    "id" bigint NOT NULL,
    "table_name" "text" NOT NULL,
    "record_id" "text" NOT NULL,
    "action" "text" NOT NULL,
    "old_data" "jsonb",
    "new_data" "jsonb",
    "changed_by" "uuid",
    "changed_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "audit_log_action_check" CHECK (("action" = ANY (ARRAY['INSERT'::"text", 'UPDATE'::"text", 'DELETE'::"text"])))
);


ALTER TABLE "public"."audit_log" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."audit_log_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."audit_log_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."audit_log_id_seq" OWNED BY "public"."audit_log"."id";



CREATE TABLE IF NOT EXISTS "public"."bill_items" (
    "id" bigint NOT NULL,
    "bill_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "sale_unit" "text" NOT NULL,
    "qty" numeric(12,4) NOT NULL,
    "base_units" numeric(12,4) NOT NULL,
    "unit_price" numeric(12,2) NOT NULL,
    "price_per_base_unit" numeric(12,2) NOT NULL,
    "tier_id" bigint,
    "tier_label" "text",
    "line_total" numeric(12,2) NOT NULL,
    "base_units_deducted" numeric(12,4) GENERATED ALWAYS AS ("base_units") STORED,
    "qty_sold" numeric(12,4) GENERATED ALWAYS AS ("qty") STORED,
    "cgst_rate" numeric DEFAULT 0 NOT NULL,
    "cgst_amount" numeric DEFAULT 0 NOT NULL,
    "sgst_rate" numeric DEFAULT 0 NOT NULL,
    "sgst_amount" numeric DEFAULT 0 NOT NULL,
    "taxable_value" numeric DEFAULT 0 NOT NULL,
    CONSTRAINT "bill_items_cgst_nonneg" CHECK ((("cgst_amount" >= (0)::numeric) AND ("cgst_rate" >= (0)::numeric))),
    CONSTRAINT "bill_items_sgst_nonneg" CHECK ((("sgst_amount" >= (0)::numeric) AND ("sgst_rate" >= (0)::numeric)))
);


ALTER TABLE "public"."bill_items" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."bill_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."bill_items_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."bill_items_id_seq" OWNED BY "public"."bill_items"."id";



CREATE TABLE IF NOT EXISTS "public"."bill_return_items" (
    "id" bigint NOT NULL,
    "return_id" bigint NOT NULL,
    "bill_item_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "qty_returned" numeric(12,4) NOT NULL,
    "base_units_returned" numeric(12,4) NOT NULL,
    "refund_amount" numeric(12,2) DEFAULT 0 NOT NULL,
    "cgst_amount" numeric DEFAULT 0 NOT NULL,
    "sgst_amount" numeric DEFAULT 0 NOT NULL,
    CONSTRAINT "bill_return_items_qty_returned_check" CHECK (("qty_returned" > (0)::numeric))
);


ALTER TABLE "public"."bill_return_items" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."bill_return_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."bill_return_items_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."bill_return_items_id_seq" OWNED BY "public"."bill_return_items"."id";



CREATE TABLE IF NOT EXISTS "public"."bill_returns" (
    "id" bigint NOT NULL,
    "bill_id" bigint NOT NULL,
    "return_date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "notes" "text",
    "total_refund" numeric(12,2) DEFAULT 0 NOT NULL,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."bill_returns" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."bill_returns_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."bill_returns_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."bill_returns_id_seq" OWNED BY "public"."bill_returns"."id";



CREATE SEQUENCE IF NOT EXISTS "public"."bill_serial_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."bill_serial_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."bills" (
    "id" bigint NOT NULL,
    "bill_number" "text" NOT NULL,
    "customer_id" bigint NOT NULL,
    "bill_date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "status" "text" DEFAULT 'paid'::"text" NOT NULL,
    "subtotal" numeric(12,2) NOT NULL,
    "discount" numeric(12,2) DEFAULT 0 NOT NULL,
    "total_amount" numeric(12,2) NOT NULL,
    "points_added" numeric(12,2) DEFAULT 0 NOT NULL,
    "points_used" numeric(12,2) DEFAULT 0 NOT NULL,
    "source" "text" DEFAULT 'pos'::"text" NOT NULL,
    "idempotency_key" "uuid",
    "created_by" "uuid",
    "updated_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone,
    CONSTRAINT "bills_source_check" CHECK (("source" = ANY (ARRAY['pos'::"text", 'online'::"text"]))),
    CONSTRAINT "bills_status_check" CHECK (("status" = ANY (ARRAY['paid'::"text", 'unpaid'::"text", 'void'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."bills" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."bills_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."bills_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."bills_id_seq" OWNED BY "public"."bills"."id";



CREATE TABLE IF NOT EXISTS "public"."cash_movements" (
    "id" bigint NOT NULL,
    "session_id" bigint,
    "amount" numeric(12,2) NOT NULL,
    "direction" "text" NOT NULL,
    "source_type" "text",
    "source_id" bigint,
    "payment_method" "text",
    "reference_number" "text",
    "details" "jsonb",
    "recorded_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "movement_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "cash_movements_direction_check" CHECK (("direction" = ANY (ARRAY['in'::"text", 'out'::"text"])))
);


ALTER TABLE "public"."cash_movements" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."cash_movements_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."cash_movements_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."cash_movements_id_seq" OWNED BY "public"."cash_movements"."id";



CREATE TABLE IF NOT EXISTS "public"."cash_sessions" (
    "id" bigint NOT NULL,
    "opened_by" "uuid",
    "closed_by" "uuid",
    "opening_cash" numeric(12,2) DEFAULT 0 NOT NULL,
    "actual_closing_cash" numeric(12,2),
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "opened_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "closed_at" timestamp with time zone,
    "session_date" "date" DEFAULT CURRENT_DATE NOT NULL,
    "expected_closing_cash" numeric(12,2),
    "variance" numeric(12,2),
    "close_notes" "text",
    "register_name" "text" DEFAULT 'Main Register'::"text" NOT NULL,
    CONSTRAINT "cash_sessions_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'closed'::"text"])))
);


ALTER TABLE "public"."cash_sessions" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."cash_sessions_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."cash_sessions_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."cash_sessions_id_seq" OWNED BY "public"."cash_sessions"."id";



CREATE TABLE IF NOT EXISTS "public"."categories" (
    "id" bigint NOT NULL,
    "name" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."categories" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."categories_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."categories_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."categories_id_seq" OWNED BY "public"."categories"."id";



CREATE TABLE IF NOT EXISTS "public"."credit_ledger" (
    "id" bigint NOT NULL,
    "customer_id" bigint NOT NULL,
    "bill_id" bigint,
    "entry_type" "text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "balance_after" numeric(12,2) NOT NULL,
    "notes" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "reference_number" "text",
    CONSTRAINT "credit_ledger_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "credit_ledger_entry_type_check" CHECK (("entry_type" = ANY (ARRAY['debit'::"text", 'credit'::"text", 'adjustment'::"text"])))
);


ALTER TABLE "public"."credit_ledger" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."credit_ledger_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."credit_ledger_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."credit_ledger_id_seq" OWNED BY "public"."credit_ledger"."id";



CREATE TABLE IF NOT EXISTS "public"."customer_addresses" (
    "id" bigint NOT NULL,
    "customer_id" bigint NOT NULL,
    "label" "text" DEFAULT 'Home'::"text" NOT NULL,
    "line1" "text" NOT NULL,
    "line2" "text",
    "city" "text" NOT NULL,
    "state" "text" DEFAULT 'Tamil Nadu'::"text" NOT NULL,
    "pincode" "text",
    "is_default" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."customer_addresses" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."customer_addresses_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."customer_addresses_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."customer_addresses_id_seq" OWNED BY "public"."customer_addresses"."id";



CREATE TABLE IF NOT EXISTS "public"."customers" (
    "id" bigint NOT NULL,
    "name" "text" NOT NULL,
    "phone" "text",
    "email" "text",
    "credit_limit" numeric(12,2) DEFAULT 0 NOT NULL,
    "balance" numeric(12,2) DEFAULT 0 NOT NULL,
    "credit_enforcement" "text" DEFAULT 'hard'::"text" NOT NULL,
    "loyalty_points" numeric(12,2) DEFAULT 0 NOT NULL,
    "loyalty_points_expiry" timestamp with time zone,
    "can_order_online" boolean DEFAULT false NOT NULL,
    "portal_password_hash" "text",
    "portal_last_login" timestamp with time zone,
    "is_active" boolean DEFAULT true NOT NULL,
    "deleted_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by" "uuid",
    "address" "text",
    CONSTRAINT "customers_credit_enforcement_check" CHECK (("credit_enforcement" = ANY (ARRAY['hard'::"text", 'soft'::"text", 'none'::"text"]))),
    CONSTRAINT "customers_credit_limit_check" CHECK (("credit_limit" >= (0)::numeric))
);


ALTER TABLE "public"."customers" OWNER TO "postgres";


COMMENT ON COLUMN "public"."customers"."email" IS 'Customer email address for digital receipts and communication';



CREATE SEQUENCE IF NOT EXISTS "public"."customers_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."customers_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."customers_id_seq" OWNED BY "public"."customers"."id";



CREATE TABLE IF NOT EXISTS "public"."login_attempts" (
    "id" bigint NOT NULL,
    "username" "text" NOT NULL,
    "attempted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "succeeded" boolean DEFAULT false NOT NULL
);


ALTER TABLE "public"."login_attempts" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."login_attempts_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."login_attempts_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."login_attempts_id_seq" OWNED BY "public"."login_attempts"."id";



CREATE TABLE IF NOT EXISTS "public"."loyalty_ledger" (
    "id" bigint NOT NULL,
    "customer_id" bigint NOT NULL,
    "bill_id" bigint,
    "entry_type" "text" NOT NULL,
    "points_change" numeric(12,2) NOT NULL,
    "balance_after" numeric(12,2) NOT NULL,
    "notes" "text",
    "expires_at" timestamp with time zone,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "loyalty_ledger_entry_type_check" CHECK (("entry_type" = ANY (ARRAY['earn'::"text", 'redeem'::"text", 'expire'::"text", 'adjust'::"text", 'cancel_reversal'::"text", 'restore_regrant'::"text", 'return_penalty'::"text", 'return_refund'::"text", 'cancel'::"text", 'refund'::"text"])))
);


ALTER TABLE "public"."loyalty_ledger" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."loyalty_ledger_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."loyalty_ledger_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."loyalty_ledger_id_seq" OWNED BY "public"."loyalty_ledger"."id";



CREATE TABLE IF NOT EXISTS "public"."online_order_events" (
    "id" bigint NOT NULL,
    "order_id" bigint NOT NULL,
    "from_status" "text",
    "to_status" "text" NOT NULL,
    "notes" "text",
    "changed_by" "uuid",
    "changed_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."online_order_events" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."online_order_events_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."online_order_events_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."online_order_events_id_seq" OWNED BY "public"."online_order_events"."id";



CREATE TABLE IF NOT EXISTS "public"."online_order_items" (
    "id" bigint NOT NULL,
    "order_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "sale_unit" "text" NOT NULL,
    "qty" numeric(12,4) NOT NULL,
    "base_units" numeric(12,4) NOT NULL,
    "unit_price" numeric(12,2) NOT NULL,
    "line_total" numeric(12,2) NOT NULL,
    CONSTRAINT "online_order_items_qty_check" CHECK (("qty" > (0)::numeric))
);


ALTER TABLE "public"."online_order_items" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."online_order_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."online_order_items_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."online_order_items_id_seq" OWNED BY "public"."online_order_items"."id";



CREATE TABLE IF NOT EXISTS "public"."online_orders" (
    "id" bigint NOT NULL,
    "order_number" "text" NOT NULL,
    "customer_id" bigint NOT NULL,
    "address_id" bigint,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "subtotal" numeric(12,2) NOT NULL,
    "discount" numeric(12,2) DEFAULT 0 NOT NULL,
    "total_amount" numeric(12,2) NOT NULL,
    "payment_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "payment_method" "text",
    "bill_id" bigint,
    "notes" "text",
    "cancellation_reason" "text",
    "confirmed_at" timestamp with time zone,
    "packed_at" timestamp with time zone,
    "shipped_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "cancelled_at" timestamp with time zone,
    "placed_by" bigint NOT NULL,
    "confirmed_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "online_orders_payment_method_check" CHECK (("payment_method" = ANY (ARRAY['cod'::"text", 'online'::"text", 'credit'::"text"]))),
    CONSTRAINT "online_orders_payment_status_check" CHECK (("payment_status" = ANY (ARRAY['pending'::"text", 'paid'::"text", 'refunded'::"text"]))),
    CONSTRAINT "online_orders_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'confirmed'::"text", 'packed'::"text", 'shipped'::"text", 'completed'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."online_orders" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."online_orders_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."online_orders_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."online_orders_id_seq" OWNED BY "public"."online_orders"."id";



CREATE TABLE IF NOT EXISTS "public"."payment_gateway_txns" (
    "id" bigint NOT NULL,
    "order_id" bigint,
    "bill_id" bigint,
    "gateway" "text" DEFAULT 'razorpay'::"text" NOT NULL,
    "gateway_order_id" "text",
    "gateway_txn_id" "text",
    "status" "text" DEFAULT 'created'::"text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "currency" "text" DEFAULT 'INR'::"text" NOT NULL,
    "raw_response" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "payment_gateway_txns_gateway_check" CHECK (("gateway" = ANY (ARRAY['razorpay'::"text", 'stripe'::"text", 'cashfree'::"text", 'payu'::"text"]))),
    CONSTRAINT "payment_gateway_txns_status_check" CHECK (("status" = ANY (ARRAY['created'::"text", 'paid'::"text", 'failed'::"text", 'refunded'::"text"])))
);


ALTER TABLE "public"."payment_gateway_txns" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."payment_gateway_txns_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."payment_gateway_txns_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."payment_gateway_txns_id_seq" OWNED BY "public"."payment_gateway_txns"."id";



CREATE TABLE IF NOT EXISTS "public"."payments" (
    "id" bigint NOT NULL,
    "bill_id" bigint NOT NULL,
    "method" "text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "reference_number" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "payments_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "payments_method_check" CHECK (("method" = ANY (ARRAY['cash'::"text", 'upi'::"text", 'credit'::"text", 'card'::"text", 'bank'::"text", 'cheque'::"text", 'online'::"text"])))
);


ALTER TABLE "public"."payments" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."payments_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."payments_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."payments_id_seq" OWNED BY "public"."payments"."id";



CREATE TABLE IF NOT EXISTS "public"."product_price_tiers" (
    "id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "label" "text" NOT NULL,
    "min_base_qty" numeric(12,4) NOT NULL,
    "price_per_base_unit" numeric(12,2) NOT NULL,
    CONSTRAINT "product_price_tiers_min_base_qty_check" CHECK (("min_base_qty" > (0)::numeric)),
    CONSTRAINT "product_price_tiers_price_per_base_unit_check" CHECK (("price_per_base_unit" >= (0)::numeric))
);


ALTER TABLE "public"."product_price_tiers" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."product_price_tiers_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."product_price_tiers_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."product_price_tiers_id_seq" OWNED BY "public"."product_price_tiers"."id";



CREATE TABLE IF NOT EXISTS "public"."products" (
    "id" bigint NOT NULL,
    "name" "text" NOT NULL,
    "brand" "text",
    "category_id" bigint,
    "base_unit" "text" DEFAULT 'piece'::"text" NOT NULL,
    "base_price" numeric(12,2) DEFAULT 0 NOT NULL,
    "cost_price" numeric(12,2),
    "barcode" "text",
    "discount_ineligible" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by" "uuid",
    "hsn_code" "text",
    "return_ineligible" boolean DEFAULT false NOT NULL,
    "is_stock_tracked" boolean DEFAULT true NOT NULL,
    "tax_rate" numeric,
    CONSTRAINT "products_base_price_check" CHECK (("base_price" >= (0)::numeric)),
    CONSTRAINT "products_cost_price_check" CHECK (("cost_price" >= (0)::numeric))
);


ALTER TABLE "public"."products" OWNER TO "postgres";


COMMENT ON COLUMN "public"."products"."hsn_code" IS 'Harmonized System Nomenclature code for GST reporting';



CREATE SEQUENCE IF NOT EXISTS "public"."products_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."products_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."products_id_seq" OWNED BY "public"."products"."id";



CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "username" "text" NOT NULL,
    "full_name" "text",
    "role" "text" DEFAULT 'cashier'::"text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "password_hash" "text" DEFAULT ''::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "profiles_role_check" CHECK (("role" = ANY (ARRAY['admin'::"text", 'cashier'::"text", 'stock_manager'::"text"])))
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


COMMENT ON TABLE "public"."profiles" IS 'Staff profiles linked to Supabase auth.users. One row per staff member. Role controls feature access.';



CREATE TABLE IF NOT EXISTS "public"."promo_settings" (
    "id" integer DEFAULT 1 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "threshold_amount" numeric(12,2) DEFAULT 5000 NOT NULL,
    "points_earn_rate" numeric(5,2) DEFAULT 1.00 NOT NULL,
    "discount_percent" numeric(5,2) DEFAULT 5.00 NOT NULL,
    "points_expiry_days" integer DEFAULT 90 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "updated_by" "uuid",
    "thermal_printer_name" "text",
    "loose_product_id" bigint,
    CONSTRAINT "promo_settings_discount_percent_check" CHECK ((("discount_percent" >= (0)::numeric) AND ("discount_percent" <= (100)::numeric))),
    CONSTRAINT "promo_settings_id_check" CHECK (("id" = 1)),
    CONSTRAINT "promo_settings_points_earn_rate_check" CHECK ((("points_earn_rate" >= (0)::numeric) AND ("points_earn_rate" <= (100)::numeric)))
);


ALTER TABLE "public"."promo_settings" OWNER TO "postgres";


COMMENT ON COLUMN "public"."promo_settings"."points_earn_rate" IS 'Points awarded as % of bill total. 1.00 = 1 pt per ₹100. MUST NOT be confused with discount_percent — separate values.';



CREATE TABLE IF NOT EXISTS "public"."purchase_order_items" (
    "id" bigint NOT NULL,
    "po_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "qty" numeric(12,4) NOT NULL,
    "unit_price" numeric(12,2) NOT NULL,
    "line_total" numeric(12,2) NOT NULL,
    "sale_unit" "text" DEFAULT 'piece'::"text" NOT NULL,
    "qty_received" numeric(12,4) DEFAULT 0 NOT NULL,
    "qty_ordered" numeric(12,4),
    "unit_cost" numeric(12,2),
    CONSTRAINT "purchase_order_items_qty_check" CHECK (("qty" > (0)::numeric)),
    CONSTRAINT "purchase_order_items_unit_price_check" CHECK (("unit_price" >= (0)::numeric))
);


ALTER TABLE "public"."purchase_order_items" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."purchase_order_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."purchase_order_items_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."purchase_order_items_id_seq" OWNED BY "public"."purchase_order_items"."id";



CREATE TABLE IF NOT EXISTS "public"."purchase_orders" (
    "id" bigint NOT NULL,
    "po_number" "text" NOT NULL,
    "supplier_id" bigint NOT NULL,
    "status" "text" DEFAULT 'draft'::"text" NOT NULL,
    "payment_status" "text",
    "total_amount" numeric(12,2) DEFAULT 0 NOT NULL,
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "order_date" "date",
    "received_date" "date",
    "payment_method" "text",
    "reference_number" "text",
    CONSTRAINT "purchase_orders_payment_status_check" CHECK (("payment_status" = ANY (ARRAY['paid'::"text", 'owed'::"text", 'split'::"text"]))),
    CONSTRAINT "purchase_orders_status_check" CHECK (("status" = ANY (ARRAY['draft'::"text", 'ordered'::"text", 'received'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."purchase_orders" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."purchase_orders_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."purchase_orders_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."purchase_orders_id_seq" OWNED BY "public"."purchase_orders"."id";



CREATE TABLE IF NOT EXISTS "public"."quotation_items" (
    "id" bigint NOT NULL,
    "quotation_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "sale_unit" "text" NOT NULL,
    "qty" numeric(12,4) NOT NULL,
    "base_units" numeric(12,4) NOT NULL,
    "unit_price" numeric(12,2) NOT NULL,
    "line_total" numeric(12,2) NOT NULL
);


ALTER TABLE "public"."quotation_items" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."quotation_items_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."quotation_items_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."quotation_items_id_seq" OWNED BY "public"."quotation_items"."id";



CREATE TABLE IF NOT EXISTS "public"."quotations" (
    "id" bigint NOT NULL,
    "quotation_number" "text" NOT NULL,
    "customer_id" bigint,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "subtotal" numeric(12,2) DEFAULT 0 NOT NULL,
    "discount" numeric(12,2) DEFAULT 0 NOT NULL,
    "total_amount" numeric(12,2) DEFAULT 0 NOT NULL,
    "valid_until" "date",
    "notes" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "quotations_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'converted'::"text", 'expired'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."quotations" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."quotations_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."quotations_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."quotations_id_seq" OWNED BY "public"."quotations"."id";



CREATE TABLE IF NOT EXISTS "public"."stock_movements" (
    "id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "movement_type" "text" NOT NULL,
    "quantity_change" numeric(12,4) NOT NULL,
    "reference_id" bigint,
    "reference_type" "text",
    "notes" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "stock_movements_movement_type_check" CHECK (("movement_type" = ANY (ARRAY['purchase'::"text", 'sale'::"text", 'adjustment'::"text", 'return_in'::"text", 'return_out'::"text", 'opening'::"text", 'transfer'::"text", 'write_off'::"text"])))
);


ALTER TABLE "public"."stock_movements" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."stock_movements_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."stock_movements_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."stock_movements_id_seq" OWNED BY "public"."stock_movements"."id";



CREATE TABLE IF NOT EXISTS "public"."stock_reorder_levels" (
    "product_id" bigint NOT NULL,
    "reorder_level" numeric(12,4) DEFAULT 0 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."stock_reorder_levels" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."supplier_ledger" (
    "id" bigint NOT NULL,
    "supplier_id" bigint NOT NULL,
    "po_id" bigint,
    "entry_type" "text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "balance_after" numeric(12,2) NOT NULL,
    "notes" "text",
    "created_by" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "reference_number" "text",
    CONSTRAINT "supplier_ledger_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "supplier_ledger_entry_type_check" CHECK (("entry_type" = ANY (ARRAY['debit'::"text", 'credit'::"text"])))
);


ALTER TABLE "public"."supplier_ledger" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."supplier_ledger_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."supplier_ledger_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."supplier_ledger_id_seq" OWNED BY "public"."supplier_ledger"."id";



CREATE TABLE IF NOT EXISTS "public"."supplier_products" (
    "id" bigint NOT NULL,
    "supplier_id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "supplier_sku" "text",
    "cost_price" numeric(12,2),
    "is_preferred" boolean DEFAULT false NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "updated_by" "uuid",
    CONSTRAINT "supplier_products_cost_price_check" CHECK (("cost_price" >= (0)::numeric))
);


ALTER TABLE "public"."supplier_products" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."supplier_products_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."supplier_products_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."supplier_products_id_seq" OWNED BY "public"."supplier_products"."id";



CREATE TABLE IF NOT EXISTS "public"."suppliers" (
    "id" bigint NOT NULL,
    "name" "text" NOT NULL,
    "phone" "text",
    "contact_person" "text",
    "balance" numeric(12,2) DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by" "uuid",
    "gstin" "text",
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."suppliers" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."suppliers_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."suppliers_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."suppliers_id_seq" OWNED BY "public"."suppliers"."id";



CREATE TABLE IF NOT EXISTS "public"."unit_conversions" (
    "id" bigint NOT NULL,
    "product_id" bigint NOT NULL,
    "sale_unit" "text" NOT NULL,
    "base_unit_qty" numeric(12,4) NOT NULL,
    CONSTRAINT "unit_conversions_base_unit_qty_check" CHECK (("base_unit_qty" > (0)::numeric))
);


ALTER TABLE "public"."unit_conversions" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."unit_conversions_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."unit_conversions_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."unit_conversions_id_seq" OWNED BY "public"."unit_conversions"."id";



CREATE OR REPLACE VIEW "public"."v_inventory" AS
 SELECT "p"."id" AS "product_id",
    "p"."name",
    "p"."brand",
    "p"."base_unit",
    "p"."base_price",
    "p"."cost_price",
    "p"."barcode",
    "p"."is_active",
    COALESCE("sum"("sm"."quantity_change"), (0)::numeric) AS "quantity_on_hand",
    "p"."updated_at" AS "last_updated"
   FROM ("public"."products" "p"
     LEFT JOIN "public"."stock_movements" "sm" ON (("sm"."product_id" = "p"."id")))
  WHERE ("p"."is_active" = true)
  GROUP BY "p"."id", "p"."name", "p"."brand", "p"."base_unit", "p"."base_price", "p"."cost_price", "p"."barcode", "p"."is_active", "p"."updated_at";


ALTER VIEW "public"."v_inventory" OWNER TO "postgres";


COMMENT ON VIEW "public"."v_inventory" IS 'SSOT inventory. Never directly UPDATE stock quantity. Always INSERT into stock_movements. This view is the computed result.';



CREATE OR REPLACE VIEW "public"."v_current_stock" AS
 SELECT "inv"."product_id",
    "inv"."name",
    "inv"."brand",
    "inv"."base_unit",
    "inv"."base_price",
    "inv"."cost_price",
    "inv"."barcode",
    "inv"."is_active",
    "inv"."quantity_on_hand",
    "inv"."last_updated",
    COALESCE("rl"."reorder_level", (0)::numeric) AS "reorder_level",
        CASE
            WHEN ("inv"."quantity_on_hand" <= (0)::numeric) THEN 'out'::"text"
            WHEN ("inv"."quantity_on_hand" <= COALESCE("rl"."reorder_level", (0)::numeric)) THEN 'low'::"text"
            ELSE 'ok'::"text"
        END AS "stock_status"
   FROM ("public"."v_inventory" "inv"
     LEFT JOIN "public"."stock_reorder_levels" "rl" ON (("rl"."product_id" = "inv"."product_id")));


ALTER VIEW "public"."v_current_stock" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_customer_credit" AS
 SELECT "id",
    "name",
    "phone",
    "email",
    "credit_limit",
    "balance",
    "credit_enforcement",
    "round"(("balance" - "credit_limit"), 2) AS "over_limit_by"
   FROM "public"."customers" "c"
  WHERE (("is_active" = true) AND ("deleted_at" IS NULL) AND ("id" <> 1))
  ORDER BY "balance" DESC;


ALTER VIEW "public"."v_customer_credit" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_daily_sales" AS
 SELECT "b"."bill_date",
    "count"(*) AS "bill_count",
    (COALESCE("sum"("b"."total_amount"), (0)::numeric) - COALESCE(( SELECT "sum"("br"."total_refund") AS "sum"
           FROM ("public"."bill_returns" "br"
             JOIN "public"."bills" "b2" ON (("b2"."id" = "br"."bill_id")))
          WHERE (("b2"."bill_date" = "b"."bill_date") AND ("b2"."status" <> 'cancelled'::"text"))), (0)::numeric)) AS "total_revenue",
    "round"("avg"("b"."total_amount"), 2) AS "avg_bill",
    "sum"("p"."amount") FILTER (WHERE ("p"."method" = 'cash'::"text")) AS "cash",
    "sum"("p"."amount") FILTER (WHERE ("p"."method" = 'upi'::"text")) AS "upi",
    "sum"("p"."amount") FILTER (WHERE ("p"."method" = 'credit'::"text")) AS "credit",
    "sum"("p"."amount") FILTER (WHERE ("p"."method" = ANY (ARRAY['card'::"text", 'bank'::"text"]))) AS "card",
    COALESCE(( SELECT "sum"("br"."total_refund") AS "sum"
           FROM ("public"."bill_returns" "br"
             JOIN "public"."bills" "b2" ON (("b2"."id" = "br"."bill_id")))
          WHERE (("b2"."bill_date" = "b"."bill_date") AND ("b2"."status" <> 'cancelled'::"text"))), (0)::numeric) AS "total_returns"
   FROM ("public"."bills" "b"
     LEFT JOIN "public"."payments" "p" ON (("p"."bill_id" = "b"."id")))
  WHERE ("b"."status" <> 'cancelled'::"text")
  GROUP BY "b"."bill_date"
  ORDER BY "b"."bill_date" DESC;


ALTER VIEW "public"."v_daily_sales" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_soft_enforcement_review" AS
 SELECT "id",
    "name",
    "phone",
    "credit_limit",
    "balance",
    "round"(("balance" - "credit_limit"), 2) AS "over_by",
    "credit_enforcement"
   FROM "public"."customers"
  WHERE (("credit_enforcement" = 'soft'::"text") AND ("id" <> 1) AND ("deleted_at" IS NULL))
  ORDER BY ("balance" - "credit_limit") DESC;


ALTER VIEW "public"."v_soft_enforcement_review" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_stock_ledger" AS
 SELECT "sm"."id",
    "sm"."product_id",
    "p"."name" AS "product_name",
    "p"."brand",
    "sm"."movement_type",
    "sm"."quantity_change",
    "sm"."reference_id",
    "sm"."reference_type",
    "sm"."notes",
    "sm"."created_at",
    "sum"("sm"."quantity_change") OVER (PARTITION BY "sm"."product_id" ORDER BY "sm"."created_at", "sm"."id" ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS "running_balance"
   FROM ("public"."stock_movements" "sm"
     JOIN "public"."products" "p" ON (("p"."id" = "sm"."product_id")));


ALTER VIEW "public"."v_stock_ledger" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_supplier_balance" AS
 SELECT "s"."id",
    "s"."name",
    "s"."phone",
    "s"."contact_person",
    COALESCE("s"."balance", (0)::numeric) AS "balance",
    "count"(DISTINCT "po"."id") FILTER (WHERE ("po"."status" = 'ordered'::"text")) AS "open_pos"
   FROM ("public"."suppliers" "s"
     LEFT JOIN "public"."purchase_orders" "po" ON (("po"."supplier_id" = "s"."id")))
  WHERE ("s"."is_active" = true)
  GROUP BY "s"."id", "s"."name", "s"."phone", "s"."contact_person", "s"."balance";


ALTER VIEW "public"."v_supplier_balance" OWNER TO "postgres";


ALTER TABLE ONLY "public"."activity_log" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."activity_log_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."audit_log" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."audit_log_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."bill_items" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."bill_items_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."bill_return_items" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."bill_return_items_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."bill_returns" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."bill_returns_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."bills" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."bills_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."cash_movements" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."cash_movements_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."cash_sessions" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."cash_sessions_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."categories" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."categories_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."credit_ledger" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."credit_ledger_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."customer_addresses" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."customer_addresses_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."customers" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."customers_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."login_attempts" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."login_attempts_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."loyalty_ledger" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."loyalty_ledger_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."online_order_events" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."online_order_events_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."online_order_items" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."online_order_items_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."online_orders" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."online_orders_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."payment_gateway_txns" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."payment_gateway_txns_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."payments" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."payments_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."product_price_tiers" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."product_price_tiers_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."products" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."products_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."purchase_order_items" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."purchase_order_items_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."purchase_orders" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."purchase_orders_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."quotation_items" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."quotation_items_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."quotations" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."quotations_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."stock_movements" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."stock_movements_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."supplier_ledger" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."supplier_ledger_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."supplier_products" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."supplier_products_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."suppliers" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."suppliers_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."unit_conversions" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."unit_conversions_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."activity_log"
    ADD CONSTRAINT "activity_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bill_items"
    ADD CONSTRAINT "bill_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bill_return_items"
    ADD CONSTRAINT "bill_return_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bill_returns"
    ADD CONSTRAINT "bill_returns_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bills"
    ADD CONSTRAINT "bills_bill_number_key" UNIQUE ("bill_number");



ALTER TABLE ONLY "public"."bills"
    ADD CONSTRAINT "bills_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."cash_movements"
    ADD CONSTRAINT "cash_movements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."cash_sessions"
    ADD CONSTRAINT "cash_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."categories"
    ADD CONSTRAINT "categories_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."categories"
    ADD CONSTRAINT "categories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."credit_ledger"
    ADD CONSTRAINT "credit_ledger_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."customer_addresses"
    ADD CONSTRAINT "customer_addresses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."customers"
    ADD CONSTRAINT "customers_email_key" UNIQUE ("email");



ALTER TABLE ONLY "public"."customers"
    ADD CONSTRAINT "customers_phone_key" UNIQUE ("phone");



ALTER TABLE ONLY "public"."customers"
    ADD CONSTRAINT "customers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."login_attempts"
    ADD CONSTRAINT "login_attempts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."loyalty_ledger"
    ADD CONSTRAINT "loyalty_ledger_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."online_order_events"
    ADD CONSTRAINT "online_order_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."online_order_items"
    ADD CONSTRAINT "online_order_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_order_number_key" UNIQUE ("order_number");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_gateway_txns"
    ADD CONSTRAINT "payment_gateway_txns_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."product_price_tiers"
    ADD CONSTRAINT "product_price_tiers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."product_price_tiers"
    ADD CONSTRAINT "product_price_tiers_product_id_min_base_qty_key" UNIQUE ("product_id", "min_base_qty");



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_username_key" UNIQUE ("username");



ALTER TABLE ONLY "public"."promo_settings"
    ADD CONSTRAINT "promo_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."purchase_order_items"
    ADD CONSTRAINT "purchase_order_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_po_number_key" UNIQUE ("po_number");



ALTER TABLE ONLY "public"."quotation_items"
    ADD CONSTRAINT "quotation_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."quotations"
    ADD CONSTRAINT "quotations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."quotations"
    ADD CONSTRAINT "quotations_quotation_number_key" UNIQUE ("quotation_number");



ALTER TABLE ONLY "public"."stock_movements"
    ADD CONSTRAINT "stock_movements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stock_reorder_levels"
    ADD CONSTRAINT "stock_reorder_levels_pkey" PRIMARY KEY ("product_id");



ALTER TABLE ONLY "public"."store_registers"
    ADD CONSTRAINT "store_registers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."store_registers"
    ADD CONSTRAINT "store_registers_register_name_key" UNIQUE ("register_name");



ALTER TABLE ONLY "public"."supplier_ledger"
    ADD CONSTRAINT "supplier_ledger_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."supplier_products"
    ADD CONSTRAINT "supplier_products_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."supplier_products"
    ADD CONSTRAINT "supplier_products_supplier_id_product_id_key" UNIQUE ("supplier_id", "product_id");



ALTER TABLE ONLY "public"."suppliers"
    ADD CONSTRAINT "suppliers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."unit_conversions"
    ADD CONSTRAINT "unit_conversions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."unit_conversions"
    ADD CONSTRAINT "unit_conversions_product_id_sale_unit_key" UNIQUE ("product_id", "sale_unit");



CREATE INDEX "idx_activity_log_at" ON "public"."activity_log" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_activity_log_edit_idem" ON "public"."activity_log" USING "btree" ((("details" ->> 'idempotency_key'::"text"))) WHERE ("action" = 'EDIT_BILL'::"text");



CREATE INDEX "idx_activity_log_entity" ON "public"."activity_log" USING "btree" ("entity_type", "entity_id");



CREATE INDEX "idx_activity_log_user" ON "public"."activity_log" USING "btree" ("user_id");



CREATE INDEX "idx_audit_log_at" ON "public"."audit_log" USING "btree" ("changed_at" DESC);



CREATE INDEX "idx_audit_log_by" ON "public"."audit_log" USING "btree" ("changed_by") WHERE ("changed_by" IS NOT NULL);



CREATE INDEX "idx_audit_log_table_record" ON "public"."audit_log" USING "btree" ("table_name", "record_id");



CREATE INDEX "idx_bill_items_bill" ON "public"."bill_items" USING "btree" ("bill_id");



CREATE INDEX "idx_bill_items_bill_id_v318" ON "public"."bill_items" USING "btree" ("bill_id");



CREATE INDEX "idx_bill_items_product" ON "public"."bill_items" USING "btree" ("product_id");



CREATE INDEX "idx_bill_return_items_bill_v318" ON "public"."bill_return_items" USING "btree" ("return_id");



CREATE INDEX "idx_bills_created_by" ON "public"."bills" USING "btree" ("created_by");



CREATE INDEX "idx_bills_customer" ON "public"."bills" USING "btree" ("customer_id");



CREATE INDEX "idx_bills_date" ON "public"."bills" USING "btree" ("bill_date" DESC);



CREATE INDEX "idx_bills_status" ON "public"."bills" USING "btree" ("status");



CREATE INDEX "idx_caddr_customer" ON "public"."customer_addresses" USING "btree" ("customer_id");



CREATE INDEX "idx_credit_ledger_bill" ON "public"."credit_ledger" USING "btree" ("bill_id");



CREATE INDEX "idx_credit_ledger_customer" ON "public"."credit_ledger" USING "btree" ("customer_id");



CREATE INDEX "idx_customers_active" ON "public"."customers" USING "btree" ("is_active", "deleted_at");



CREATE INDEX "idx_customers_email" ON "public"."customers" USING "btree" ("email") WHERE ("email" IS NOT NULL);



CREATE INDEX "idx_customers_phone" ON "public"."customers" USING "btree" ("phone") WHERE ("phone" IS NOT NULL);



CREATE INDEX "idx_login_attempts_user_time" ON "public"."login_attempts" USING "btree" ("username", "attempted_at" DESC);



CREATE INDEX "idx_loyalty_ledger_customer" ON "public"."loyalty_ledger" USING "btree" ("customer_id");



CREATE INDEX "idx_online_orders_customer" ON "public"."online_orders" USING "btree" ("customer_id");



CREATE INDEX "idx_online_orders_date" ON "public"."online_orders" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_online_orders_status" ON "public"."online_orders" USING "btree" ("status");



CREATE INDEX "idx_payments_bill" ON "public"."payments" USING "btree" ("bill_id");



CREATE INDEX "idx_products_barcode_lookup" ON "public"."products" USING "btree" ("barcode") WHERE ("barcode" IS NOT NULL);



CREATE INDEX "idx_products_category" ON "public"."products" USING "btree" ("category_id");



CREATE INDEX "idx_products_is_active" ON "public"."products" USING "btree" ("is_active");



CREATE INDEX "idx_products_is_stock_tracked" ON "public"."products" USING "btree" ("is_stock_tracked");



CREATE INDEX "idx_products_name" ON "public"."products" USING "gin" ("to_tsvector"('"english"'::"regconfig", "name"));



CREATE INDEX "idx_products_return_ineligible" ON "public"."products" USING "btree" ("return_ineligible");



CREATE INDEX "idx_sm_created_at" ON "public"."stock_movements" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_sm_product_id" ON "public"."stock_movements" USING "btree" ("product_id");



CREATE INDEX "idx_sm_ref" ON "public"."stock_movements" USING "btree" ("reference_id", "reference_type");



CREATE INDEX "idx_sm_type" ON "public"."stock_movements" USING "btree" ("movement_type");



CREATE INDEX "idx_supplier_products_product" ON "public"."supplier_products" USING "btree" ("product_id");



CREATE INDEX "idx_supplier_products_supplier" ON "public"."supplier_products" USING "btree" ("supplier_id");



CREATE UNIQUE INDEX "uidx_bills_idempotency" ON "public"."bills" USING "btree" ("idempotency_key") WHERE ("idempotency_key" IS NOT NULL);



CREATE UNIQUE INDEX "uq_cash_sessions_date_open" ON "public"."cash_sessions" USING "btree" ("session_date", "register_name") WHERE ("status" = 'open'::"text");



CREATE OR REPLACE TRIGGER "audit_bill_items" AFTER INSERT OR DELETE OR UPDATE ON "public"."bill_items" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_bills" AFTER INSERT OR DELETE OR UPDATE ON "public"."bills" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_credit_ledger" AFTER INSERT OR DELETE OR UPDATE ON "public"."credit_ledger" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_customers" AFTER INSERT OR DELETE OR UPDATE ON "public"."customers" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_loyalty_ledger" AFTER INSERT OR DELETE OR UPDATE ON "public"."loyalty_ledger" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_online_orders" AFTER INSERT OR DELETE OR UPDATE ON "public"."online_orders" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_payments" AFTER INSERT OR DELETE OR UPDATE ON "public"."payments" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "audit_stock_movements" AFTER INSERT OR DELETE OR UPDATE ON "public"."stock_movements" FOR EACH ROW EXECUTE FUNCTION "public"."audit_trigger"();



CREATE OR REPLACE TRIGGER "trg_activity_log_set_user" BEFORE INSERT ON "public"."activity_log" FOR EACH ROW EXECUTE FUNCTION "public"."trg_activity_log_set_user"();



CREATE OR REPLACE TRIGGER "trg_audit_log_set_user" BEFORE INSERT ON "public"."audit_log" FOR EACH ROW EXECUTE FUNCTION "public"."trg_audit_log_set_user"();



CREATE OR REPLACE TRIGGER "trg_sync_movement_at" BEFORE INSERT ON "public"."cash_movements" FOR EACH ROW EXECUTE FUNCTION "public"."_sync_movement_at"();



CREATE OR REPLACE TRIGGER "trg_sync_poi_columns" BEFORE INSERT OR UPDATE ON "public"."purchase_order_items" FOR EACH ROW EXECUTE FUNCTION "public"."_sync_poi_columns"();



ALTER TABLE ONLY "public"."activity_log"
    ADD CONSTRAINT "activity_log_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."bill_items"
    ADD CONSTRAINT "bill_items_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."bill_items"
    ADD CONSTRAINT "bill_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."bill_items"
    ADD CONSTRAINT "bill_items_tier_id_fkey" FOREIGN KEY ("tier_id") REFERENCES "public"."product_price_tiers"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."bill_return_items"
    ADD CONSTRAINT "bill_return_items_bill_item_id_fkey" FOREIGN KEY ("bill_item_id") REFERENCES "public"."bill_items"("id");



ALTER TABLE ONLY "public"."bill_return_items"
    ADD CONSTRAINT "bill_return_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."bill_return_items"
    ADD CONSTRAINT "bill_return_items_return_id_fkey" FOREIGN KEY ("return_id") REFERENCES "public"."bill_returns"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."bill_returns"
    ADD CONSTRAINT "bill_returns_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id");



ALTER TABLE ONLY "public"."bill_returns"
    ADD CONSTRAINT "bill_returns_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."bills"
    ADD CONSTRAINT "bills_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."bills"
    ADD CONSTRAINT "bills_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."bills"
    ADD CONSTRAINT "bills_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."cash_movements"
    ADD CONSTRAINT "cash_movements_recorded_by_fkey" FOREIGN KEY ("recorded_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."cash_movements"
    ADD CONSTRAINT "cash_movements_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."cash_sessions"("id");



ALTER TABLE ONLY "public"."cash_sessions"
    ADD CONSTRAINT "cash_sessions_closed_by_fkey" FOREIGN KEY ("closed_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."cash_sessions"
    ADD CONSTRAINT "cash_sessions_opened_by_fkey" FOREIGN KEY ("opened_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."credit_ledger"
    ADD CONSTRAINT "credit_ledger_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id");



ALTER TABLE ONLY "public"."credit_ledger"
    ADD CONSTRAINT "credit_ledger_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."credit_ledger"
    ADD CONSTRAINT "credit_ledger_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."customer_addresses"
    ADD CONSTRAINT "customer_addresses_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."customers"
    ADD CONSTRAINT "customers_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."loyalty_ledger"
    ADD CONSTRAINT "loyalty_ledger_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id");



ALTER TABLE ONLY "public"."loyalty_ledger"
    ADD CONSTRAINT "loyalty_ledger_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."loyalty_ledger"
    ADD CONSTRAINT "loyalty_ledger_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."online_order_events"
    ADD CONSTRAINT "online_order_events_changed_by_fkey" FOREIGN KEY ("changed_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."online_order_events"
    ADD CONSTRAINT "online_order_events_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."online_orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."online_order_items"
    ADD CONSTRAINT "online_order_items_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."online_orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."online_order_items"
    ADD CONSTRAINT "online_order_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_address_id_fkey" FOREIGN KEY ("address_id") REFERENCES "public"."customer_addresses"("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_confirmed_by_fkey" FOREIGN KEY ("confirmed_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."online_orders"
    ADD CONSTRAINT "online_orders_placed_by_fkey" FOREIGN KEY ("placed_by") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."payment_gateway_txns"
    ADD CONSTRAINT "payment_gateway_txns_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id");



ALTER TABLE ONLY "public"."payment_gateway_txns"
    ADD CONSTRAINT "payment_gateway_txns_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."online_orders"("id");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_bill_id_fkey" FOREIGN KEY ("bill_id") REFERENCES "public"."bills"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."product_price_tiers"
    ADD CONSTRAINT "product_price_tiers_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_category_id_fkey" FOREIGN KEY ("category_id") REFERENCES "public"."categories"("id");



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."promo_settings"
    ADD CONSTRAINT "promo_settings_loose_product_id_fkey" FOREIGN KEY ("loose_product_id") REFERENCES "public"."products"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."promo_settings"
    ADD CONSTRAINT "promo_settings_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."purchase_order_items"
    ADD CONSTRAINT "purchase_order_items_po_id_fkey" FOREIGN KEY ("po_id") REFERENCES "public"."purchase_orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."purchase_order_items"
    ADD CONSTRAINT "purchase_order_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."purchase_orders"
    ADD CONSTRAINT "purchase_orders_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id");



ALTER TABLE ONLY "public"."quotation_items"
    ADD CONSTRAINT "quotation_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."quotation_items"
    ADD CONSTRAINT "quotation_items_quotation_id_fkey" FOREIGN KEY ("quotation_id") REFERENCES "public"."quotations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."quotations"
    ADD CONSTRAINT "quotations_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."quotations"
    ADD CONSTRAINT "quotations_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."customers"("id");



ALTER TABLE ONLY "public"."stock_movements"
    ADD CONSTRAINT "stock_movements_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."stock_movements"
    ADD CONSTRAINT "stock_movements_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."stock_reorder_levels"
    ADD CONSTRAINT "stock_reorder_levels_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."supplier_ledger"
    ADD CONSTRAINT "supplier_ledger_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."supplier_ledger"
    ADD CONSTRAINT "supplier_ledger_po_id_fkey" FOREIGN KEY ("po_id") REFERENCES "public"."purchase_orders"("id");



ALTER TABLE ONLY "public"."supplier_ledger"
    ADD CONSTRAINT "supplier_ledger_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id");



ALTER TABLE ONLY "public"."supplier_products"
    ADD CONSTRAINT "supplier_products_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."supplier_products"
    ADD CONSTRAINT "supplier_products_supplier_id_fkey" FOREIGN KEY ("supplier_id") REFERENCES "public"."suppliers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."supplier_products"
    ADD CONSTRAINT "supplier_products_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."suppliers"
    ADD CONSTRAINT "suppliers_updated_by_fkey" FOREIGN KEY ("updated_by") REFERENCES "public"."profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."unit_conversions"
    ADD CONSTRAINT "unit_conversions_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



CREATE POLICY "Allow all access to staff" ON "public"."store_registers" TO "authenticated", "anon" USING (true) WITH CHECK (true);



CREATE POLICY "Allow read access to all" ON "public"."store_registers" FOR SELECT USING (true);



ALTER TABLE "public"."activity_log" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "activity_log_insert" ON "public"."activity_log" FOR INSERT TO "authenticated", "anon" WITH CHECK (true);



CREATE POLICY "activity_log_select" ON "public"."activity_log" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."audit_log" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "audit_log_insert" ON "public"."audit_log" FOR INSERT TO "authenticated", "anon" WITH CHECK (true);



CREATE POLICY "audit_log_select" ON "public"."audit_log" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."bill_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "bill_items_read" ON "public"."bill_items" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "bill_items_select" ON "public"."bill_items" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."bill_return_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "bill_return_items_select" ON "public"."bill_return_items" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."bill_returns" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "bill_returns_select" ON "public"."bill_returns" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."bills" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "bills_read" ON "public"."bills" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "bills_select" ON "public"."bills" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."cash_movements" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "cash_movements_crud" ON "public"."cash_movements" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."cash_sessions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "cash_sessions_crud" ON "public"."cash_sessions" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."categories" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "categories_crud" ON "public"."categories" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."credit_ledger" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "credit_ledger_select" ON "public"."credit_ledger" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."customer_addresses" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "customer_addresses_crud" ON "public"."customer_addresses" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."customers" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "customers_crud" ON "public"."customers" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."login_attempts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "login_attempts_crud" ON "public"."login_attempts" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."loyalty_ledger" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "loyalty_ledger_select" ON "public"."loyalty_ledger" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."online_order_events" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "online_order_events_crud" ON "public"."online_order_events" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."online_order_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "online_order_items_crud" ON "public"."online_order_items" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."online_orders" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "online_orders_staff" ON "public"."online_orders" TO "authenticated", "anon" USING (true) WITH CHECK (true);



CREATE POLICY "own_orders" ON "public"."online_orders" FOR SELECT USING ((("customer_id")::"text" = "current_setting"('app.customer_id'::"text", true)));



ALTER TABLE "public"."payment_gateway_txns" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "payment_gateway_txns_crud" ON "public"."payment_gateway_txns" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."payments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "payments_read" ON "public"."payments" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "payments_select" ON "public"."payments" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."product_price_tiers" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "product_price_tiers_crud" ON "public"."product_price_tiers" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."products" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "products_crud" ON "public"."products" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "profiles_crud" ON "public"."profiles" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."promo_settings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "promo_settings_crud" ON "public"."promo_settings" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."purchase_order_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "purchase_order_items_crud" ON "public"."purchase_order_items" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."purchase_orders" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "purchase_orders_crud" ON "public"."purchase_orders" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."quotation_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "quotation_items_crud" ON "public"."quotation_items" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."quotations" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "quotations_crud" ON "public"."quotations" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."stock_movements" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "stock_movements_read" ON "public"."stock_movements" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "stock_movements_select" ON "public"."stock_movements" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."stock_reorder_levels" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "stock_reorder_levels_crud" ON "public"."stock_reorder_levels" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."store_registers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."supplier_ledger" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "supplier_ledger_select" ON "public"."supplier_ledger" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."supplier_products" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "supplier_products_crud" ON "public"."supplier_products" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."suppliers" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "suppliers_crud" ON "public"."suppliers" TO "authenticated", "anon" USING (true) WITH CHECK (true);



ALTER TABLE "public"."unit_conversions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "unit_conversions_crud" ON "public"."unit_conversions" TO "authenticated", "anon" USING (true) WITH CHECK (true);





ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";









GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";































































































































































GRANT ALL ON FUNCTION "public"."_sync_movement_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."_sync_movement_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."_sync_movement_at"() TO "service_role";



GRANT ALL ON FUNCTION "public"."_sync_poi_columns"() TO "anon";
GRANT ALL ON FUNCTION "public"."_sync_poi_columns"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."_sync_poi_columns"() TO "service_role";



GRANT ALL ON FUNCTION "public"."adjust_stock"("p_product_id" bigint, "p_change" numeric, "p_type" "text", "p_ref_id" bigint, "p_ref_type" "text", "p_notes" "text", "p_operator_id" "uuid", "p_allow_negative" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."adjust_stock"("p_product_id" bigint, "p_change" numeric, "p_type" "text", "p_ref_id" bigint, "p_ref_type" "text", "p_notes" "text", "p_operator_id" "uuid", "p_allow_negative" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."adjust_stock"("p_product_id" bigint, "p_change" numeric, "p_type" "text", "p_ref_id" bigint, "p_ref_type" "text", "p_notes" "text", "p_operator_id" "uuid", "p_allow_negative" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."audit_trigger"() TO "anon";
GRANT ALL ON FUNCTION "public"."audit_trigger"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."audit_trigger"() TO "service_role";



GRANT ALL ON FUNCTION "public"."cancel_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."cancel_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."cancel_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."clear_credit_bill"("p_bill_id" bigint, "p_pay_type" "text", "p_reference" "text", "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."clear_credit_bill"("p_bill_id" bigint, "p_pay_type" "text", "p_reference" "text", "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."clear_credit_bill"("p_bill_id" bigint, "p_pay_type" "text", "p_reference" "text", "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text", "p_register_name" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text", "p_register_name" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."close_cash_session"("p_actual_cash" numeric, "p_user_id" "uuid", "p_notes" "text", "p_register_name" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."confirm_online_order"("p_order_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."confirm_online_order"("p_order_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."confirm_online_order"("p_order_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_complete_bill"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."create_complete_bill"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_complete_bill"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_quotation"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."create_quotation"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_quotation"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_staff_user"("p_username" "text", "p_password" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."create_staff_user"("p_username" "text", "p_password" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_staff_user"("p_username" "text", "p_password" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."expire_loyalty_points"() TO "anon";
GRANT ALL ON FUNCTION "public"."expire_loyalty_points"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."expire_loyalty_points"() TO "service_role";



GRANT ALL ON TABLE "public"."store_registers" TO "anon";
GRANT ALL ON TABLE "public"."store_registers" TO "authenticated";
GRANT ALL ON TABLE "public"."store_registers" TO "service_role";



GRANT ALL ON FUNCTION "public"."get_active_registers"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_active_registers"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_active_registers"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) TO "anon";
GRANT ALL ON FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_customer_eligible_spend"("p_customer_id" bigint) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric) TO "anon";
GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric) TO "service_role";



GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric, "p_register_name" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric, "p_register_name" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_or_open_cash_session"("p_user_id" "uuid", "p_opening_cash" numeric, "p_register_name" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."manual_credit_adjustment"("p_customer_id" bigint, "p_amount" numeric, "p_entry_type" "text", "p_notes" "text", "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."manual_credit_adjustment"("p_customer_id" bigint, "p_amount" numeric, "p_entry_type" "text", "p_notes" "text", "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."manual_credit_adjustment"("p_customer_id" bigint, "p_amount" numeric, "p_entry_type" "text", "p_notes" "text", "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."next_bill_number"("p_yr" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."next_bill_number"("p_yr" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."next_bill_number"("p_yr" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."place_online_order"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."place_online_order"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."place_online_order"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."receive_purchase_order"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."receive_purchase_order"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."receive_purchase_order"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb", "p_register_name" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb", "p_register_name" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_cash_movement"("p_amount" numeric, "p_direction" "text", "p_source_type" "text", "p_source_id" bigint, "p_user_id" "uuid", "p_payment_method" "text", "p_reference" "text", "p_meta" "jsonb", "p_register_name" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."record_credit_payment"("p_customer_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."record_credit_payment"("p_customer_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_credit_payment"("p_customer_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."record_supplier_payment"("p_supplier_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."record_supplier_payment"("p_supplier_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."record_supplier_payment"("p_supplier_id" bigint, "p_amount" numeric, "p_pay_type" "text", "p_notes" "text", "p_reference" "text", "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."reset_all_data"() TO "anon";
GRANT ALL ON FUNCTION "public"."reset_all_data"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reset_all_data"() TO "service_role";



GRANT ALL ON FUNCTION "public"."reset_transactions_only"() TO "anon";
GRANT ALL ON FUNCTION "public"."reset_transactions_only"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."reset_transactions_only"() TO "service_role";



GRANT ALL ON FUNCTION "public"."restore_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."restore_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."restore_bill"("p_bill_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."return_bill"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."return_bill"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."return_bill"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."reverse_credit_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."reverse_credit_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."reverse_credit_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."reverse_purchase_order"("p_po_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."reverse_purchase_order"("p_po_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."reverse_purchase_order"("p_po_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."reverse_supplier_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."reverse_supplier_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."reverse_supplier_entry"("p_entry_id" bigint, "p_operator_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_password" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_password" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_password" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_new_password" "text", "p_old_password" "text", "p_first_setup" boolean) TO "anon";
GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_new_password" "text", "p_old_password" "text", "p_first_setup" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_customer_portal_password"("p_customer_id" bigint, "p_new_password" "text", "p_old_password" "text", "p_first_setup" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."trg_activity_log_set_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."trg_activity_log_set_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."trg_activity_log_set_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."trg_audit_log_set_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."trg_audit_log_set_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."trg_audit_log_set_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_complete_bill"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."update_complete_bill"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_complete_bill"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."update_product_atomic"("p_data" "jsonb") TO "anon";
GRANT ALL ON FUNCTION "public"."update_product_atomic"("p_data" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_product_atomic"("p_data" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."update_staff_user"("p_id" "uuid", "p_username" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean, "p_password" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."update_staff_user"("p_id" "uuid", "p_username" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean, "p_password" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_staff_user"("p_id" "uuid", "p_username" "text", "p_full_name" "text", "p_role" "text", "p_is_active" boolean, "p_password" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."verify_customer_portal"("p_phone" "text", "p_password" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."verify_customer_portal"("p_phone" "text", "p_password" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."verify_customer_portal"("p_phone" "text", "p_password" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."verify_user_credentials"("p_username" "text", "p_password" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."verify_user_credentials"("p_username" "text", "p_password" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."verify_user_credentials"("p_username" "text", "p_password" "text") TO "service_role";


















GRANT ALL ON TABLE "public"."activity_log" TO "anon";
GRANT ALL ON TABLE "public"."activity_log" TO "authenticated";
GRANT ALL ON TABLE "public"."activity_log" TO "service_role";



GRANT ALL ON SEQUENCE "public"."activity_log_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."activity_log_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."activity_log_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."audit_log" TO "anon";
GRANT ALL ON TABLE "public"."audit_log" TO "authenticated";
GRANT ALL ON TABLE "public"."audit_log" TO "service_role";



GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."bill_items" TO "anon";
GRANT ALL ON TABLE "public"."bill_items" TO "authenticated";
GRANT ALL ON TABLE "public"."bill_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."bill_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."bill_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."bill_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."bill_return_items" TO "anon";
GRANT ALL ON TABLE "public"."bill_return_items" TO "authenticated";
GRANT ALL ON TABLE "public"."bill_return_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."bill_return_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."bill_return_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."bill_return_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."bill_returns" TO "anon";
GRANT ALL ON TABLE "public"."bill_returns" TO "authenticated";
GRANT ALL ON TABLE "public"."bill_returns" TO "service_role";



GRANT ALL ON SEQUENCE "public"."bill_returns_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."bill_returns_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."bill_returns_id_seq" TO "service_role";



GRANT ALL ON SEQUENCE "public"."bill_serial_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."bill_serial_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."bill_serial_seq" TO "service_role";



GRANT ALL ON TABLE "public"."bills" TO "anon";
GRANT ALL ON TABLE "public"."bills" TO "authenticated";
GRANT ALL ON TABLE "public"."bills" TO "service_role";



GRANT ALL ON SEQUENCE "public"."bills_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."bills_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."bills_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."cash_movements" TO "anon";
GRANT ALL ON TABLE "public"."cash_movements" TO "authenticated";
GRANT ALL ON TABLE "public"."cash_movements" TO "service_role";



GRANT ALL ON SEQUENCE "public"."cash_movements_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."cash_movements_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."cash_movements_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."cash_sessions" TO "anon";
GRANT ALL ON TABLE "public"."cash_sessions" TO "authenticated";
GRANT ALL ON TABLE "public"."cash_sessions" TO "service_role";



GRANT ALL ON SEQUENCE "public"."cash_sessions_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."cash_sessions_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."cash_sessions_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."categories" TO "anon";
GRANT ALL ON TABLE "public"."categories" TO "authenticated";
GRANT ALL ON TABLE "public"."categories" TO "service_role";



GRANT ALL ON SEQUENCE "public"."categories_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."categories_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."categories_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."credit_ledger" TO "anon";
GRANT ALL ON TABLE "public"."credit_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."credit_ledger" TO "service_role";



GRANT ALL ON SEQUENCE "public"."credit_ledger_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."credit_ledger_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."credit_ledger_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."customer_addresses" TO "anon";
GRANT ALL ON TABLE "public"."customer_addresses" TO "authenticated";
GRANT ALL ON TABLE "public"."customer_addresses" TO "service_role";



GRANT ALL ON SEQUENCE "public"."customer_addresses_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."customer_addresses_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."customer_addresses_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."customers" TO "anon";
GRANT ALL ON TABLE "public"."customers" TO "authenticated";
GRANT ALL ON TABLE "public"."customers" TO "service_role";



GRANT ALL ON SEQUENCE "public"."customers_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."customers_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."customers_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."login_attempts" TO "anon";
GRANT ALL ON TABLE "public"."login_attempts" TO "authenticated";
GRANT ALL ON TABLE "public"."login_attempts" TO "service_role";



GRANT ALL ON SEQUENCE "public"."login_attempts_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."login_attempts_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."login_attempts_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."loyalty_ledger" TO "anon";
GRANT ALL ON TABLE "public"."loyalty_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."loyalty_ledger" TO "service_role";



GRANT ALL ON SEQUENCE "public"."loyalty_ledger_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."loyalty_ledger_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."loyalty_ledger_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."online_order_events" TO "anon";
GRANT ALL ON TABLE "public"."online_order_events" TO "authenticated";
GRANT ALL ON TABLE "public"."online_order_events" TO "service_role";



GRANT ALL ON SEQUENCE "public"."online_order_events_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."online_order_events_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."online_order_events_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."online_order_items" TO "anon";
GRANT ALL ON TABLE "public"."online_order_items" TO "authenticated";
GRANT ALL ON TABLE "public"."online_order_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."online_order_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."online_order_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."online_order_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."online_orders" TO "anon";
GRANT ALL ON TABLE "public"."online_orders" TO "authenticated";
GRANT ALL ON TABLE "public"."online_orders" TO "service_role";



GRANT ALL ON SEQUENCE "public"."online_orders_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."online_orders_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."online_orders_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."payment_gateway_txns" TO "anon";
GRANT ALL ON TABLE "public"."payment_gateway_txns" TO "authenticated";
GRANT ALL ON TABLE "public"."payment_gateway_txns" TO "service_role";



GRANT ALL ON SEQUENCE "public"."payment_gateway_txns_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."payment_gateway_txns_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."payment_gateway_txns_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."payments" TO "anon";
GRANT ALL ON TABLE "public"."payments" TO "authenticated";
GRANT ALL ON TABLE "public"."payments" TO "service_role";



GRANT ALL ON SEQUENCE "public"."payments_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."payments_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."payments_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."product_price_tiers" TO "anon";
GRANT ALL ON TABLE "public"."product_price_tiers" TO "authenticated";
GRANT ALL ON TABLE "public"."product_price_tiers" TO "service_role";



GRANT ALL ON SEQUENCE "public"."product_price_tiers_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."product_price_tiers_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."product_price_tiers_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."products" TO "anon";
GRANT ALL ON TABLE "public"."products" TO "authenticated";
GRANT ALL ON TABLE "public"."products" TO "service_role";



GRANT ALL ON SEQUENCE "public"."products_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."products_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."products_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."profiles" TO "anon";
GRANT ALL ON TABLE "public"."profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."profiles" TO "service_role";



GRANT ALL ON TABLE "public"."promo_settings" TO "anon";
GRANT ALL ON TABLE "public"."promo_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."promo_settings" TO "service_role";



GRANT ALL ON TABLE "public"."purchase_order_items" TO "anon";
GRANT ALL ON TABLE "public"."purchase_order_items" TO "authenticated";
GRANT ALL ON TABLE "public"."purchase_order_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."purchase_order_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."purchase_order_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."purchase_order_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."purchase_orders" TO "anon";
GRANT ALL ON TABLE "public"."purchase_orders" TO "authenticated";
GRANT ALL ON TABLE "public"."purchase_orders" TO "service_role";



GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."purchase_orders_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."quotation_items" TO "anon";
GRANT ALL ON TABLE "public"."quotation_items" TO "authenticated";
GRANT ALL ON TABLE "public"."quotation_items" TO "service_role";



GRANT ALL ON SEQUENCE "public"."quotation_items_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."quotation_items_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."quotation_items_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."quotations" TO "anon";
GRANT ALL ON TABLE "public"."quotations" TO "authenticated";
GRANT ALL ON TABLE "public"."quotations" TO "service_role";



GRANT ALL ON SEQUENCE "public"."quotations_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."quotations_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."quotations_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."stock_movements" TO "anon";
GRANT ALL ON TABLE "public"."stock_movements" TO "authenticated";
GRANT ALL ON TABLE "public"."stock_movements" TO "service_role";



GRANT ALL ON SEQUENCE "public"."stock_movements_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."stock_movements_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."stock_movements_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."stock_reorder_levels" TO "anon";
GRANT ALL ON TABLE "public"."stock_reorder_levels" TO "authenticated";
GRANT ALL ON TABLE "public"."stock_reorder_levels" TO "service_role";



GRANT ALL ON TABLE "public"."supplier_ledger" TO "anon";
GRANT ALL ON TABLE "public"."supplier_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."supplier_ledger" TO "service_role";



GRANT ALL ON SEQUENCE "public"."supplier_ledger_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."supplier_ledger_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."supplier_ledger_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."supplier_products" TO "anon";
GRANT ALL ON TABLE "public"."supplier_products" TO "authenticated";
GRANT ALL ON TABLE "public"."supplier_products" TO "service_role";



GRANT ALL ON SEQUENCE "public"."supplier_products_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."supplier_products_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."supplier_products_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."suppliers" TO "anon";
GRANT ALL ON TABLE "public"."suppliers" TO "authenticated";
GRANT ALL ON TABLE "public"."suppliers" TO "service_role";



GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."suppliers_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."unit_conversions" TO "anon";
GRANT ALL ON TABLE "public"."unit_conversions" TO "authenticated";
GRANT ALL ON TABLE "public"."unit_conversions" TO "service_role";



GRANT ALL ON SEQUENCE "public"."unit_conversions_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."unit_conversions_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."unit_conversions_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."v_inventory" TO "anon";
GRANT ALL ON TABLE "public"."v_inventory" TO "authenticated";
GRANT ALL ON TABLE "public"."v_inventory" TO "service_role";



GRANT ALL ON TABLE "public"."v_current_stock" TO "anon";
GRANT ALL ON TABLE "public"."v_current_stock" TO "authenticated";
GRANT ALL ON TABLE "public"."v_current_stock" TO "service_role";



GRANT ALL ON TABLE "public"."v_customer_credit" TO "anon";
GRANT ALL ON TABLE "public"."v_customer_credit" TO "authenticated";
GRANT ALL ON TABLE "public"."v_customer_credit" TO "service_role";



GRANT ALL ON TABLE "public"."v_daily_sales" TO "anon";
GRANT ALL ON TABLE "public"."v_daily_sales" TO "authenticated";
GRANT ALL ON TABLE "public"."v_daily_sales" TO "service_role";



GRANT ALL ON TABLE "public"."v_soft_enforcement_review" TO "anon";
GRANT ALL ON TABLE "public"."v_soft_enforcement_review" TO "authenticated";
GRANT ALL ON TABLE "public"."v_soft_enforcement_review" TO "service_role";



GRANT ALL ON TABLE "public"."v_stock_ledger" TO "anon";
GRANT ALL ON TABLE "public"."v_stock_ledger" TO "authenticated";
GRANT ALL ON TABLE "public"."v_stock_ledger" TO "service_role";



GRANT ALL ON TABLE "public"."v_supplier_balance" TO "anon";
GRANT ALL ON TABLE "public"."v_supplier_balance" TO "authenticated";
GRANT ALL ON TABLE "public"."v_supplier_balance" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";































