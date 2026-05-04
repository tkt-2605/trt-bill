-- ============================================================
-- TRT ShopOS — Part 4C: Cash & Credit Functions
-- ============================================================

-- ── get_or_open_cash_session (with register) ────────────────
CREATE OR REPLACE FUNCTION public.get_or_open_cash_session(p_user_id uuid DEFAULT NULL, p_opening_cash numeric DEFAULT 0, p_register_name text DEFAULT 'Main Register')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_id bigint; v_status text;
BEGIN
  SELECT id, status INTO v_id, v_status FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND register_name = p_register_name ORDER BY id DESC LIMIT 1;
  IF v_id IS NOT NULL THEN RETURN jsonb_build_object('id', v_id, 'status', v_status, 'existed', true, 'register_name', p_register_name); END IF;
  INSERT INTO public.cash_sessions(session_date, opening_cash, status, opened_by, opened_at, register_name)
  VALUES (CURRENT_DATE, ROUND(COALESCE(p_opening_cash, 0), 2), 'open', p_user_id, now(), p_register_name) RETURNING id INTO v_id;
  IF COALESCE(p_opening_cash, 0) > 0 THEN
    INSERT INTO public.cash_movements(session_id, amount, direction, source_type, payment_method, reference_number, details, recorded_by)
    VALUES (v_id, ROUND(p_opening_cash, 2), 'in', 'opening_balance', 'cash', 'Opening', jsonb_build_object('note', 'Opening cash balance', 'register_name', p_register_name), p_user_id);
  END IF;
  RETURN jsonb_build_object('id', v_id, 'status', 'open', 'existed', false, 'register_name', p_register_name);
END; $$;

-- ── get_or_open_cash_session (legacy without register) ──────
CREATE OR REPLACE FUNCTION public.get_or_open_cash_session(p_user_id uuid DEFAULT NULL, p_opening_cash numeric DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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
END; $$;

-- ── close_cash_session (with register) ──────────────────────
CREATE OR REPLACE FUNCTION public.close_cash_session(p_actual_cash numeric, p_user_id uuid DEFAULT NULL, p_notes text DEFAULT NULL, p_register_name text DEFAULT 'Main Register')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_session record; v_in_total numeric := 0; v_out_total numeric := 0; v_expected numeric; v_variance numeric;
BEGIN
  SELECT * INTO v_session FROM public.cash_sessions WHERE session_date = CURRENT_DATE AND status = 'open' AND register_name = p_register_name FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NO_OPEN_SESSION' USING ERRCODE = 'P0030'; END IF;
  SELECT COALESCE(SUM(amount) FILTER (WHERE direction = 'in'), 0), COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total FROM public.cash_movements WHERE session_id = v_session.id;
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);
  UPDATE public.cash_sessions SET status='closed', closed_at=now(), closed_by=p_user_id, actual_closing_cash=ROUND(COALESCE(p_actual_cash,0),2), expected_closing_cash=v_expected, variance=v_variance, close_notes=p_notes WHERE id = v_session.id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id, jsonb_build_object('expected_closing_cash', v_expected, 'actual_closing_cash', p_actual_cash, 'variance', v_variance, 'register_name', p_register_name));
  RETURN jsonb_build_object('success', true, 'session_id', v_session.id, 'variance', v_variance);
END; $$;

-- ── close_cash_session (legacy) ─────────────────────────────
CREATE OR REPLACE FUNCTION public.close_cash_session(p_actual_cash numeric, p_user_id uuid DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_session record; v_in_total numeric := 0; v_out_total numeric := 0; v_expected numeric; v_variance numeric;
BEGIN
  SELECT * INTO v_session FROM public.cash_sessions WHERE session_date = CURRENT_DATE AND status = 'open' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NO_OPEN_SESSION' USING ERRCODE = 'P0030'; END IF;
  SELECT COALESCE(SUM(amount) FILTER (WHERE direction = 'in'), 0), COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total FROM public.cash_movements WHERE session_id = v_session.id;
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);
  UPDATE public.cash_sessions SET status='closed', closed_at=now(), closed_by=p_user_id, actual_closing_cash=ROUND(COALESCE(p_actual_cash,0),2), expected_closing_cash=v_expected, variance=v_variance, close_notes=p_notes WHERE id = v_session.id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id, jsonb_build_object('expected', v_expected, 'actual', ROUND(COALESCE(p_actual_cash,0),2), 'variance', v_variance));
  RETURN jsonb_build_object('session_id', v_session.id, 'expected', v_expected, 'actual', ROUND(COALESCE(p_actual_cash,0),2), 'variance', v_variance, 'status', 'closed');
END; $$;

-- ── record_cash_movement (with register) ────────────────────
CREATE OR REPLACE FUNCTION public.record_cash_movement(p_amount numeric, p_direction text, p_source_type text DEFAULT 'manual_adjustment', p_source_id bigint DEFAULT NULL, p_user_id uuid DEFAULT NULL, p_payment_method text DEFAULT 'cash', p_reference text DEFAULT NULL, p_meta jsonb DEFAULT NULL, p_register_name text DEFAULT 'Main Register')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_session_id bigint; v_auto_opened boolean := false;
BEGIN
  IF p_amount <= 0 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0020'; END IF;
  IF p_direction NOT IN ('in','out') THEN RAISE EXCEPTION 'INVALID_DIRECTION' USING ERRCODE = 'P0021'; END IF;
  SELECT id INTO v_session_id FROM public.cash_sessions WHERE session_date = CURRENT_DATE AND status = 'open' AND register_name = p_register_name LIMIT 1;
  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(session_date, opening_cash, status, opened_by, opened_at, register_name)
    VALUES (CURRENT_DATE, 0, 'open', p_user_id, now(), p_register_name) RETURNING id INTO v_session_id;
    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id, jsonb_build_object('reason', 'No open session', 'register_name', p_register_name));
    v_auto_opened := true;
  END IF;
  INSERT INTO public.cash_movements(session_id, amount, direction, source_type, source_id, payment_method, reference_number, details, recorded_by)
  VALUES (v_session_id, ROUND(p_amount, 2), p_direction, p_source_type, p_source_id, p_payment_method, p_reference, p_meta, p_user_id);
  RETURN jsonb_build_object('success', true, 'session_id', v_session_id, 'auto_opened', v_auto_opened, 'register_name', p_register_name);
END; $$;

-- ── record_cash_movement (legacy) ───────────────────────────
CREATE OR REPLACE FUNCTION public.record_cash_movement(p_amount numeric, p_direction text, p_source_type text DEFAULT 'manual_adjustment', p_source_id bigint DEFAULT NULL, p_user_id uuid DEFAULT NULL, p_payment_method text DEFAULT 'cash', p_reference text DEFAULT NULL, p_meta jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_session_id bigint; v_move_id bigint; v_auto_opened boolean := false;
BEGIN
  IF p_amount <= 0 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0020'; END IF;
  IF p_direction NOT IN ('in','out') THEN RAISE EXCEPTION 'INVALID_DIRECTION' USING ERRCODE = 'P0021'; END IF;
  SELECT id INTO v_session_id FROM public.cash_sessions WHERE session_date = CURRENT_DATE AND status = 'open' LIMIT 1;
  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(session_date, opening_cash, status, opened_by, opened_at) VALUES (CURRENT_DATE, 0, 'open', p_user_id, now()) RETURNING id INTO v_session_id;
    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details) VALUES (p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id, jsonb_build_object('reason', 'No open session'));
    v_auto_opened := true;
  END IF;
  INSERT INTO public.cash_movements(session_id, amount, direction, source_type, source_id, payment_method, reference_number, details, recorded_by)
  VALUES (v_session_id, ROUND(p_amount, 2), p_direction, COALESCE(p_source_type, 'manual_adjustment'), p_source_id, COALESCE(p_payment_method, 'cash'), p_reference, p_meta, p_user_id) RETURNING id INTO v_move_id;
  RETURN jsonb_build_object('id', v_move_id, 'session_id', v_session_id, 'auto_opened', v_auto_opened);
END; $$;

-- ── record_credit_payment ───────────────────────────────────
CREATE OR REPLACE FUNCTION public.record_credit_payment(p_customer_id bigint, p_amount numeric, p_pay_type text, p_notes text DEFAULT NULL, p_reference text DEFAULT NULL, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_curr_bal numeric; v_new_bal numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0070'; END IF;
  SELECT c.balance INTO v_curr_bal FROM public.customers c WHERE c.id = p_customer_id AND c.is_active = true AND c.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0050'; END IF;
  IF p_amount > v_curr_bal THEN RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE' USING ERRCODE = 'P0071'; END IF;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);
  INSERT INTO public.credit_ledger(customer_id, entry_type, amount, balance_after, notes, created_by, reference_number)
  VALUES (p_customer_id, 'credit', p_amount, v_new_bal, COALESCE(p_notes, 'Payment via ' || upper(p_pay_type) || CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END), p_operator_id, p_reference);
  UPDATE public.customers SET balance = v_new_bal, updated_by = p_operator_id, updated_at = now() WHERE id = p_customer_id;
  RETURN jsonb_build_object('customer_id', p_customer_id, 'amount', p_amount, 'new_balance', v_new_bal);
END; $$;

-- ── manual_credit_adjustment ────────────────────────────────
CREATE OR REPLACE FUNCTION public.manual_credit_adjustment(p_customer_id bigint, p_amount numeric, p_entry_type text, p_notes text, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_curr_bal numeric; v_new_bal numeric;
BEGIN
  SELECT balance INTO v_curr_bal FROM public.customers WHERE id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Customer not found'; END IF;
  IF p_amount <= 0 THEN RAISE EXCEPTION 'Amount must be greater than zero'; END IF;
  IF p_entry_type = 'give_credit' THEN v_new_bal := ROUND(v_curr_bal - p_amount, 2);
  ELSIF p_entry_type = 'remove_credit' THEN v_new_bal := ROUND(v_curr_bal + p_amount, 2);
  ELSE RAISE EXCEPTION 'Invalid entry type'; END IF;
  INSERT INTO public.credit_ledger(customer_id, entry_type, amount, balance_after, notes, created_by)
  VALUES (p_customer_id, 'adjustment', p_amount, v_new_bal, '[MANUAL ADJ: ' || p_entry_type || '] ' || COALESCE(p_notes, ''), p_operator_id);
  UPDATE public.customers SET balance = v_new_bal WHERE id = p_customer_id;
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'MANUAL_CREDIT_ADJUST', 'customer', p_customer_id, jsonb_build_object('amount', p_amount, 'type', p_entry_type));
  RETURN jsonb_build_object('success', true, 'new_balance', v_new_bal);
END; $$;

-- ── reverse_credit_entry ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.reverse_credit_entry(p_entry_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_entry record; v_curr_bal numeric; v_new_bal numeric; v_change numeric;
BEGIN
  SELECT * INTO v_entry FROM public.credit_ledger WHERE id = p_entry_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0072'; END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0073'; END IF;
  SELECT c.balance INTO v_curr_bal FROM public.customers c WHERE c.id = v_entry.customer_id FOR UPDATE;
  v_change := CASE WHEN v_entry.entry_type = 'debit' THEN -v_entry.amount ELSE v_entry.amount END;
  v_new_bal := ROUND(v_curr_bal + v_change, 2);
  INSERT INTO public.credit_ledger(customer_id, entry_type, amount, balance_after, notes, created_by)
  VALUES (v_entry.customer_id, CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END, v_entry.amount, v_new_bal, '[REVERSED] ' || COALESCE(v_entry.notes, ''), p_operator_id);
  UPDATE public.credit_ledger SET notes = '[CANCELLED] ' || COALESCE(notes, '') WHERE id = p_entry_id;
  UPDATE public.customers SET balance = v_new_bal, updated_by = p_operator_id, updated_at = now() WHERE id = v_entry.customer_id;
  RETURN jsonb_build_object('entry_id', p_entry_id, 'new_balance', v_new_bal);
END; $$;
