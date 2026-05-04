-- ==============================================================================
-- TRT ShopOS PATCH v3.19 — Multi-Register Support
-- Adds register_name to cash_sessions to support multiple cash counters.
-- ==============================================================================

BEGIN;

-- Add register_name column
ALTER TABLE public.cash_sessions
  ADD COLUMN IF NOT EXISTS register_name TEXT NOT NULL DEFAULT 'Main Register';

-- Update get_or_open_cash_session
CREATE OR REPLACE FUNCTION public.get_or_open_cash_session(
  p_user_id       uuid    DEFAULT NULL,
  p_opening_cash  numeric DEFAULT 0,
  p_register_name text    DEFAULT 'Main Register'
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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

-- Update record_cash_movement
CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_amount         numeric,
  p_direction      text,
  p_source_type    text   DEFAULT 'manual_adjustment',
  p_source_id      bigint DEFAULT NULL,
  p_user_id        uuid   DEFAULT NULL,
  p_payment_method text   DEFAULT 'cash',
  p_reference      text   DEFAULT NULL,
  p_meta           jsonb  DEFAULT NULL,
  p_register_name  text   DEFAULT 'Main Register'
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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

-- Update close_cash_session
CREATE OR REPLACE FUNCTION public.close_cash_session(
  p_actual_cash numeric,
  p_user_id     uuid DEFAULT NULL,
  p_notes       text DEFAULT NULL,
  p_register_name text DEFAULT 'Main Register'
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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

COMMIT;
