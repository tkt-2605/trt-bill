-- ============================================================
-- TRT ShopOS  ·  PATCH v3.1
-- Run this ONCE after SETUP.sql has been applied.
-- Safe to re-run (all statements use IF NOT EXISTS / OR REPLACE).
--
-- Fixes:
--   P-01  customers.address column missing (frontend uses it)
--   P-02  cash_sessions column names wrong  (opening_amt → opening_cash,
--           closing_amt → actual_closing_cash, plus expected/variance cols)
--   P-03  cash_sessions.session_date column missing (was opened_at::date)
--   P-04  cash_movements column names wrong (reference → reference_number,
--           meta → details, movement_at alias)
--   P-05  bill_items backward-compat columns  (base_units_deducted, qty_sold)
--   P-06  Missing RPC: record_cash_movement
--   P-07  Missing RPC: get_or_open_cash_session
--   P-08  Missing RPC: close_cash_session
--   P-09  Missing RPC: update_complete_bill
--   P-10  RLS + grants for new RPCs
-- ============================================================

-- ============================================================
-- P-01  customers.address
-- Simple single-line text field for walk-in address note.
-- Full delivery addresses remain in customer_addresses.
-- ============================================================
ALTER TABLE public.customers
  ADD COLUMN IF NOT EXISTS address TEXT;

-- ============================================================
-- P-02 + P-03  cash_sessions column renames + new columns
-- Rename existing cols; add computed/new cols.
-- ============================================================

-- Rename opening_amt → opening_cash (only if old name still exists)
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'cash_sessions'
      AND column_name  = 'opening_amt'
  ) THEN
    ALTER TABLE public.cash_sessions
      RENAME COLUMN opening_amt TO opening_cash;
  END IF;
END;
$$;

-- Rename closing_amt → actual_closing_cash (only if old name still exists)
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'cash_sessions'
      AND column_name  = 'closing_amt'
  ) THEN
    ALTER TABLE public.cash_sessions
      RENAME COLUMN closing_amt TO actual_closing_cash;
  END IF;
END;
$$;

-- Add new columns that did not exist before
ALTER TABLE public.cash_sessions
  ADD COLUMN IF NOT EXISTS session_date        DATE NOT NULL DEFAULT CURRENT_DATE,
  ADD COLUMN IF NOT EXISTS expected_closing_cash NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS variance             NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS close_notes          TEXT;

-- Back-fill session_date from opened_at for existing rows
UPDATE public.cash_sessions
SET session_date = opened_at::date
WHERE session_date IS NULL OR session_date = CURRENT_DATE;

-- Unique index: one open session per day
CREATE UNIQUE INDEX IF NOT EXISTS uq_cash_sessions_date_open
  ON public.cash_sessions (session_date)
  WHERE status = 'open';

-- ============================================================
-- P-04  cash_movements column renames + aliases
-- ============================================================

-- Rename meta → details (only if old name still exists)
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'cash_movements'
      AND column_name  = 'meta'
  ) THEN
    ALTER TABLE public.cash_movements
      RENAME COLUMN meta TO details;
  END IF;
END;
$$;

-- Rename reference → reference_number (only if old name still exists)
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'cash_movements'
      AND column_name  = 'reference'
  ) THEN
    ALTER TABLE public.cash_movements
      RENAME COLUMN reference TO reference_number;
  END IF;
END;
$$;

-- Add movement_at as a real column (mirrors created_at, kept in sync by trigger)
ALTER TABLE public.cash_movements
  ADD COLUMN IF NOT EXISTS movement_at TIMESTAMPTZ NOT NULL DEFAULT now();

-- Back-fill movement_at from created_at for existing rows
UPDATE public.cash_movements
SET movement_at = created_at
WHERE movement_at IS NULL OR movement_at = now();

-- Trigger: keep movement_at = created_at on new inserts (they are the same thing;
-- movement_at is kept for API clarity)
CREATE OR REPLACE FUNCTION public._sync_movement_at()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.movement_at := NEW.created_at;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_movement_at ON public.cash_movements;
CREATE TRIGGER trg_sync_movement_at
  BEFORE INSERT ON public.cash_movements
  FOR EACH ROW EXECUTE FUNCTION public._sync_movement_at();

-- ============================================================
-- P-05  bill_items backward-compat columns
-- v3 renamed qty_sold → qty, base_units_deducted → base_units.
-- Add generated columns so old queries keep working without
-- changing every existing SQL or supabase client call.
-- ============================================================

-- base_units_deducted is a generated alias for base_units
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'bill_items'
      AND column_name  = 'base_units_deducted'
  ) THEN
    ALTER TABLE public.bill_items
      ADD COLUMN base_units_deducted NUMERIC(12,4)
        GENERATED ALWAYS AS (base_units) STORED;
  END IF;
END;
$$;

-- qty_sold is a generated alias for qty
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name   = 'bill_items'
      AND column_name  = 'qty_sold'
  ) THEN
    ALTER TABLE public.bill_items
      ADD COLUMN qty_sold NUMERIC(12,4)
        GENERATED ALWAYS AS (qty) STORED;
  END IF;
END;
$$;

-- ============================================================
-- P-06  record_cash_movement RPC
-- Finds the currently open cash session for today and
-- appends a movement record. Non-fatal if no open session
-- (returns a warning in the result rather than raising).
-- ============================================================
CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_amount         numeric,
  p_direction      text,          -- 'in' | 'out'
  p_source_type    text  DEFAULT 'manual_adjustment',
  p_source_id      bigint DEFAULT NULL,
  p_user_id        uuid   DEFAULT NULL,
  p_payment_method text  DEFAULT 'cash',
  p_reference      text  DEFAULT NULL,
  p_meta           jsonb DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session_id bigint;
  v_move_id    bigint;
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
  WHERE session_date = CURRENT_DATE
    AND status = 'open'
  LIMIT 1;

  IF v_session_id IS NULL THEN
    -- No open session: record to activity_log and return a warning.
    -- This keeps billing non-blocking even when cashier forgot to open a session.
    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (
      p_user_id, 'CASH_MOVEMENT_NO_SESSION',
      p_source_type, p_source_id,
      jsonb_build_object(
        'amount', p_amount, 'direction', p_direction,
        'reference', p_reference, 'meta', p_meta,
        'warning', 'No open cash session for today'
      )
    );
    RETURN jsonb_build_object('warning', 'NO_OPEN_SESSION', 'recorded_to_activity_log', true);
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

  RETURN jsonb_build_object('id', v_move_id, 'session_id', v_session_id);
END;
$$;

-- ============================================================
-- P-07  get_or_open_cash_session RPC
-- Opens a new session for today, or returns the existing one.
-- ============================================================
CREATE OR REPLACE FUNCTION public.get_or_open_cash_session(
  p_user_id     uuid    DEFAULT NULL,
  p_opening_cash numeric DEFAULT 0
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_id     bigint;
  v_status text;
BEGIN
  -- Check if a session already exists for today (any status)
  SELECT id, status INTO v_id, v_status
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE
  ORDER BY id DESC
  LIMIT 1;

  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('id', v_id, 'status', v_status, 'existed', true);
  END IF;

  -- Open a fresh session
  INSERT INTO public.cash_sessions(
    session_date, opening_cash, status, opened_by, opened_at
  ) VALUES (
    CURRENT_DATE,
    ROUND(COALESCE(p_opening_cash, 0), 2),
    'open',
    p_user_id,
    now()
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
      jsonb_build_object('note', 'Opening cash balance'),
      p_user_id
    );
  END IF;

  RETURN jsonb_build_object('id', v_id, 'status', 'open', 'existed', false);
END;
$$;

-- ============================================================
-- P-08  close_cash_session RPC
-- Closes today's open session. Calculates expected vs actual.
-- ============================================================
CREATE OR REPLACE FUNCTION public.close_cash_session(
  p_actual_cash numeric,
  p_user_id     uuid   DEFAULT NULL,
  p_notes       text   DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session    record;
  v_in_total   numeric := 0;
  v_out_total  numeric := 0;
  v_expected   numeric;
  v_variance   numeric;
BEGIN
  SELECT * INTO v_session
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE
    AND status = 'open'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NO_OPEN_SESSION: no open cash session for today'
      USING ERRCODE = 'P0030';
  END IF;

  -- Sum all movements for this session
  SELECT
    COALESCE(SUM(amount) FILTER (WHERE direction = 'in'),  0),
    COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total
  FROM public.cash_movements
  WHERE session_id = v_session.id;

  -- Expected = opening cash + all ins - all outs
  -- The opening_balance movement is already in the 'in' total so we
  -- do NOT add opening_cash again here.
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);

  UPDATE public.cash_sessions
  SET
    status                = 'closed',
    closed_at             = now(),
    closed_by             = p_user_id,
    actual_closing_cash   = ROUND(COALESCE(p_actual_cash, 0), 2),
    expected_closing_cash = v_expected,
    variance              = v_variance,
    close_notes           = p_notes
  WHERE id = v_session.id;

  -- Log closing movement (for audit trail in cash_movements table)
  INSERT INTO public.cash_movements(
    session_id, amount, direction,
    source_type, payment_method, reference_number,
    details, recorded_by
  ) VALUES (
    v_session.id,
    ROUND(COALESCE(p_actual_cash, 0), 2),
    'out',
    'closing_balance',
    'cash',
    'Closing',
    jsonb_build_object(
      'expected', v_expected,
      'actual',   ROUND(COALESCE(p_actual_cash, 0), 2),
      'variance', v_variance,
      'notes',    p_notes
    ),
    p_user_id
  );

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_user_id, 'CLOSE_CASH_SESSION', 'cash_session', v_session.id,
    jsonb_build_object(
      'opening_cash',  v_session.opening_cash,
      'expected',      v_expected,
      'actual',        ROUND(COALESCE(p_actual_cash, 0), 2),
      'variance',      v_variance,
      'notes',         p_notes
    )
  );

  RETURN jsonb_build_object(
    'id',             v_session.id,
    'expected',       v_expected,
    'actual',         ROUND(COALESCE(p_actual_cash, 0), 2),
    'variance',       v_variance
  );
END;
$$;

-- ============================================================
-- P-09  update_complete_bill RPC
-- Edits an existing paid bill atomically:
--   1. Reverses old stock deductions
--   2. Deletes old bill_items
--   3. Inserts new bill_items + deducts new stock
--   4. Updates bill totals and payment amount
-- Only allowed on same-day bills to prevent retroactive edits.
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id     bigint;
  v_bill        record;
  v_operator_id uuid;
  v_total       numeric;
  v_subtotal    numeric;
  v_discount    numeric;
  v_method      text;
  v_item        jsonb;
  v_old_item    record;
  v_pid         bigint;
  v_base_units  numeric;
  v_current     numeric;
  v_pname       text;
BEGIN
  v_bill_id     := (p_data->>'bill_id')::bigint;
  v_operator_id := (p_data->>'operator_id')::uuid;
  v_total       := (p_data->>'total_amount')::numeric;
  v_subtotal    := (p_data->>'subtotal')::numeric;
  v_discount    := COALESCE((p_data->>'discount')::numeric, 0);
  v_method      := p_data->>'pay_method';

  -- ── Guards ────────────────────────────────────────────────
  IF v_bill_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040';
  END IF;
  IF v_total IS NULL OR v_total < 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011';
  END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status != 'paid' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: status=%', v_bill.status USING ERRCODE = 'P0042';
  END IF;
  -- Only allow same-day edits
  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited'
      USING ERRCODE = 'P0043';
  END IF;

  -- ── Step 1: Reverse old stock deductions ─────────────────
  FOR v_old_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id
  LOOP
    PERFORM public.adjust_stock(
      v_old_item.product_id,
       v_old_item.base_units,   -- positive = put stock back
      'adjustment',
      v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number,
      v_operator_id
    );
  END LOOP;

  -- ── Step 2: Remove old bill_items ─────────────────────────
  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;

  -- ── Step 3: Validate + lock new stock ────────────────────
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;

    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO v_current, v_pname
    FROM public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE p.id = v_pid FOR UPDATE OF p;

    IF v_current < v_base_units THEN
      RAISE EXCEPTION
        'INSUFFICIENT_STOCK: "%" — have %, need %',
        v_pname, v_current, v_base_units
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- ── Step 4: Insert new items + deduct stock ───────────────
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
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

  -- ── Step 5: Update bill totals ───────────────────────────
  UPDATE public.bills
  SET
    subtotal     = v_subtotal,
    discount     = v_discount,
    total_amount = v_total,
    updated_at   = now()
  WHERE id = v_bill_id;

  -- ── Step 6: Update payment amount ───────────────────────
  UPDATE public.payments
  SET amount = v_total
  WHERE bill_id = v_bill_id;

  -- ── Step 7: Audit ────────────────────────────────────────
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number', v_bill.bill_number,
      'new_total',   v_total,
      'new_subtotal', v_subtotal,
      'new_discount', v_discount
    )
  );

  RETURN jsonb_build_object(
    'id',          v_bill_id,
    'bill_number', v_bill.bill_number,
    'total',       v_total
  );
END;
$$;

-- ============================================================
-- P-10  RLS + grants for new RPCs
-- ============================================================

-- New cash RPCs: authenticated only (no anon access to cash data)
REVOKE EXECUTE ON FUNCTION public.record_cash_movement(numeric,text,text,bigint,uuid,text,text,jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.record_cash_movement(numeric,text,text,bigint,uuid,text,text,jsonb) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.get_or_open_cash_session(uuid,numeric) FROM anon;
GRANT  EXECUTE ON FUNCTION public.get_or_open_cash_session(uuid,numeric) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.close_cash_session(numeric,uuid,text) FROM anon;
GRANT  EXECUTE ON FUNCTION public.close_cash_session(numeric,uuid,text) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;

-- RLS for cash_sessions (add to existing staff_all block if not covered)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename  = 'cash_sessions'
      AND policyname = 'staff_all'
  ) THEN
    CREATE POLICY staff_all ON public.cash_sessions
      FOR ALL TO authenticated USING (true);
  END IF;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename  = 'cash_movements'
      AND policyname = 'staff_all'
  ) THEN
    CREATE POLICY staff_all ON public.cash_movements
      FOR ALL TO authenticated USING (true);
  END IF;
END;
$$;

-- ============================================================
-- Reload PostgREST schema cache so new columns/RPCs are visible
-- (run in Supabase dashboard: Settings → API → Reload Schema,
--  or uncomment the line below if you have pg_notify access)
-- SELECT pg_notify('pgrst', 'reload schema');
-- ============================================================

-- ============================================================
-- P-11  purchase_orders missing columns
-- Frontend uses: order_date, received_date, payment_method,
-- reference_number, created_by
-- ============================================================
ALTER TABLE public.purchase_orders
  ADD COLUMN IF NOT EXISTS order_date       DATE,
  ADD COLUMN IF NOT EXISTS received_date    DATE,
  ADD COLUMN IF NOT EXISTS payment_method   TEXT,
  ADD COLUMN IF NOT EXISTS reference_number TEXT,
  ADD COLUMN IF NOT EXISTS created_by       UUID REFERENCES public.profiles(id) ON DELETE SET NULL;

-- Back-fill order_date from created_at for existing rows
UPDATE public.purchase_orders
SET order_date = created_at::date
WHERE order_date IS NULL;

-- ============================================================
-- P-12  purchase_order_items missing columns
-- Frontend uses: sale_unit, qty_ordered, qty_received, unit_cost
-- These are real columns. A trigger keeps qty/unit_price in sync
-- so existing queries using either name always see the same data.
-- ============================================================
ALTER TABLE public.purchase_order_items
  ADD COLUMN IF NOT EXISTS sale_unit    TEXT NOT NULL DEFAULT 'piece',
  ADD COLUMN IF NOT EXISTS qty_received NUMERIC(12,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS qty_ordered  NUMERIC(12,4),
  ADD COLUMN IF NOT EXISTS unit_cost    NUMERIC(12,2);

-- Back-fill the new columns from canonical columns for existing rows
UPDATE public.purchase_order_items
SET
  qty_ordered = qty,
  unit_cost   = unit_price
WHERE qty_ordered IS NULL OR unit_cost IS NULL;

-- Trigger: keep qty↔qty_ordered and unit_price↔unit_cost bidirectionally in sync.
-- Frontend inserts with qty_ordered/unit_cost; canonical columns are qty/unit_price.
CREATE OR REPLACE FUNCTION public._sync_poi_columns()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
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

DROP TRIGGER IF EXISTS trg_sync_poi_columns ON public.purchase_order_items;
CREATE TRIGGER trg_sync_poi_columns
  BEFORE INSERT OR UPDATE ON public.purchase_order_items
  FOR EACH ROW EXECUTE FUNCTION public._sync_poi_columns();

-- ============================================================
-- P-13  credit_ledger.reference_number
-- Used in activity log / reports display
-- ============================================================
ALTER TABLE public.credit_ledger
  ADD COLUMN IF NOT EXISTS reference_number TEXT;

-- ============================================================
-- P-14  supplier_ledger.reference_number
-- Used in supplier balance reports
-- ============================================================
ALTER TABLE public.supplier_ledger
  ADD COLUMN IF NOT EXISTS reference_number TEXT;

-- ============================================================
-- P-15  bills.updated_at
-- Required by update_complete_bill RPC (SET updated_at = now())
-- ============================================================
ALTER TABLE public.bills
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ;

-- ============================================================
-- Reload schema cache reminder
-- Run in Supabase Dashboard: Settings → API → Reload Schema
-- Or: SELECT pg_notify('pgrst', 'reload schema');
-- ============================================================

-- ============================================================
-- SECURITY PATCH v3.1-SEC
-- Addresses all P0/P1/P2/P3 findings from architecture review.
--
--   SEC-01  create_staff_user — add admin-only caller check
--   SEC-02  update_staff_user — add admin-only caller check
--   SEC-03  set_customer_portal_password — require current password
--   SEC-04  create_complete_bill — promote to SECURITY DEFINER
--   SEC-05  cancel_bill RPC — atomic cancel (replaces multi-step JS)
--   SEC-06  restore_bill RPC — atomic restore (replaces multi-step JS)
--   SEC-07  bills status CHECK — add 'unpaid' for credit bills
--   SEC-08  login_attempts — brute-force lockout table + check in verify_user_credentials
-- ============================================================

-- ============================================================
-- SEC-01 / SEC-02  Staff user RPCs — admin-only caller check
-- Any authenticated user could call these via PostgREST.
-- Now the first thing each function does is verify the caller
-- is an active admin in profiles, using auth.uid().
-- ============================================================

CREATE OR REPLACE FUNCTION public.create_staff_user(
  p_username  text,
  p_password  text,
  p_full_name text    DEFAULT NULL,
  p_role      text    DEFAULT 'cashier',
  p_is_active boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_new_id        uuid := gen_random_uuid();
  v_hash          text;
  v_caller_role   text;
BEGIN
  -- ── SECURITY: only active admins may create staff ─────────
  SELECT role INTO v_caller_role
  FROM public.profiles
  WHERE id = auth.uid() AND is_active = true;

  IF v_caller_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'FORBIDDEN: admin role required'
      USING ERRCODE = '42501';
  END IF;

  -- Validate inputs
  IF length(trim(p_username)) < 2 THEN
    RAISE EXCEPTION 'Username must be at least 2 characters' USING ERRCODE = 'P0030';
  END IF;
  IF length(p_password) < 6 THEN
    RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020';
  END IF;
  IF p_role NOT IN ('admin', 'cashier', 'stock_manager') THEN
    RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031';
  END IF;
  IF length(trim(p_username)) > 50 THEN
    RAISE EXCEPTION 'Username too long (max 50 chars)' USING ERRCODE = 'P0032';
  END IF;

  IF EXISTS (SELECT 1 FROM public.profiles WHERE username = lower(trim(p_username))) THEN
    RAISE EXCEPTION 'Username already exists' USING ERRCODE = '23505';
  END IF;

  v_hash := crypt(p_password, gen_salt('bf', 10));

  INSERT INTO auth.users (
    id, instance_id, aud, role,
    email, encrypted_password,
    email_confirmed_at, created_at, updated_at,
    raw_app_meta_data, raw_user_meta_data,
    is_sso_user, is_anonymous
  ) VALUES (
    v_new_id,
    '00000000-0000-0000-0000-000000000000',
    'authenticated', 'authenticated',
    lower(trim(p_username)) || '@staff.trt.internal',
    '',
    now(), now(), now(),
    '{"provider":"custom","providers":["custom"]}'::jsonb,
    jsonb_build_object('username', lower(trim(p_username))),
    false, false
  );

  INSERT INTO public.profiles (id, username, full_name, role, is_active, password_hash)
  VALUES (v_new_id, lower(trim(p_username)), trim(p_full_name), p_role, p_is_active, v_hash);

  RETURN jsonb_build_object(
    'id',        v_new_id,
    'username',  lower(trim(p_username)),
    'full_name', p_full_name,
    'role',      p_role
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.update_staff_user(
  p_id        uuid,
  p_username  text,
  p_full_name text    DEFAULT NULL,
  p_role      text    DEFAULT 'cashier',
  p_is_active boolean DEFAULT true,
  p_password  text    DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_hash          text;
  v_caller_role   text;
  v_caller_id     uuid;
BEGIN
  -- ── SECURITY: only active admins may update staff ─────────
  v_caller_id := auth.uid();

  SELECT role INTO v_caller_role
  FROM public.profiles
  WHERE id = v_caller_id AND is_active = true;

  IF v_caller_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'FORBIDDEN: admin role required'
      USING ERRCODE = '42501';
  END IF;

  -- An admin cannot deactivate their own account
  IF p_id = v_caller_id AND p_is_active = false THEN
    RAISE EXCEPTION 'FORBIDDEN: cannot deactivate your own account'
      USING ERRCODE = '42501';
  END IF;

  IF p_role NOT IN ('admin', 'cashier', 'stock_manager') THEN
    RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031';
  END IF;
  IF length(trim(p_username)) > 50 THEN
    RAISE EXCEPTION 'Username too long (max 50 chars)' USING ERRCODE = 'P0032';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.profiles
    WHERE username = lower(trim(p_username)) AND id <> p_id
  ) THEN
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

  UPDATE auth.users
  SET email      = lower(trim(p_username)) || '@staff.trt.internal',
      updated_at = now()
  WHERE id = p_id;

  RETURN jsonb_build_object('id', p_id, 'username', lower(trim(p_username)));
END;
$$;

-- ============================================================
-- SEC-03  set_customer_portal_password — require current password
-- Previously callable by anon with just a customer ID (account
-- takeover via sequential ID enumeration).
-- Now: caller must provide the current password to change it.
-- If customer has no password yet (first-time setup), requires
-- an explicit first_setup=true flag which is only usable via
-- authenticated (staff) session, not anon.
-- ============================================================

CREATE OR REPLACE FUNCTION public.set_customer_portal_password(
  p_customer_id   bigint,
  p_new_password  text,
  p_old_password  text    DEFAULT NULL,  -- required when customer already has a password
  p_first_setup   boolean DEFAULT false  -- true = admin/staff first-time setup
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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

-- Revoke anon from set_customer_portal_password — it now requires
-- either old password verification or an authenticated staff session.
-- Anon can still call it for self-service (with old password), but
-- unauthenticated blind resets are now impossible.
REVOKE EXECUTE ON FUNCTION public.set_customer_portal_password(bigint,text) FROM anon;
-- Grant the new 4-argument version appropriately
GRANT EXECUTE ON FUNCTION public.set_customer_portal_password(bigint,text,text,boolean) TO anon;
GRANT EXECUTE ON FUNCTION public.set_customer_portal_password(bigint,text,text,boolean) TO authenticated;

-- ============================================================
-- SEC-04  create_complete_bill — add SECURITY DEFINER
-- Was SECURITY INVOKER, relying on the caller having UPDATE on
-- products for the FOR UPDATE row lock. Explicit is better.
-- ============================================================

CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_method          := p_data->>'pay_method';
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key', '')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode', 'none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);

  -- Idempotency check
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true
      );
    END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_method NOT IN ('cash','upi','credit','card','bank','cheque') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_method USING ERRCODE = 'P0013';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against ₹% bill',
      v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Validate + lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
      INTO v_current, v_pname
      FROM public.products p
      LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
      WHERE p.id = v_pid FOR UPDATE OF p;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
          v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Step 3: Insert bill header
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status,
    subtotal, discount, total_amount,
    source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, 'paid',
    v_subtotal, v_discount, v_total,
    'pos', v_idempotency_key, v_operator_id
  )
  RETURNING id INTO v_bill_id;

  -- Step 4: Items + stock deduction
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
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
      'Bill ' || v_bill_number,
      v_operator_id
    );
  END LOOP;

  -- Step 5: Payment
  INSERT INTO public.payments(bill_id, method, amount, reference_number)
  VALUES (v_bill_id, v_method, v_total, NULLIF(p_data->>'reference_number', ''));

  -- Step 6: Credit ledger
  IF v_method = 'credit' AND v_cust_id != 1 THEN
    SELECT balance, credit_limit, credit_enforcement
    INTO v_cust_balance
    FROM public.customers WHERE id = v_cust_id FOR UPDATE;

    SELECT balance INTO v_cust_balance FROM public.customers WHERE id = v_cust_id;
    v_new_balance := COALESCE(v_cust_balance, 0) + v_total;

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_cust_id;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
          v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_cust_id, v_bill_id, 'debit', v_total,
      ROUND(v_new_balance, 2), 'Bill ' || v_bill_number, v_operator_id
    );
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
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %',
            v_curr_pts, v_points_used USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change,
          balance_after, notes, created_by
        ) VALUES (
          v_cust_id, v_bill_id, 'redeem', -v_points_used,
          ROUND(v_curr_pts - v_points_used, 2),
          'Redeemed on bill ' || v_bill_number, v_operator_id
        );
        UPDATE public.customers
        SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2)
        WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active
       AND v_loyalty_mode IN ('earn','points')
       AND v_total >= v_promo.threshold_amount
    THEN
      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);

      DECLARE v_curr_pts numeric; v_expires timestamptz;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        v_expires := NOW() + (v_promo.points_expiry_days || ' days')::interval;

        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change,
          balance_after, notes, expires_at, created_by
        ) VALUES (
          v_cust_id, v_bill_id, 'earn', v_points_added,
          ROUND(v_curr_pts + v_points_added, 2),
          'Earned on bill ' || v_bill_number, v_expires, v_operator_id
        );
        UPDATE public.customers
        SET loyalty_points        = ROUND(v_curr_pts + v_points_added, 2),
            loyalty_points_expiry = v_expires
        WHERE id = v_cust_id;
      END;
    END IF;

    UPDATE public.bills
    SET points_added = v_points_added, points_used = v_points_used
    WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false
  );
END;
$$;

-- ============================================================
-- SEC-05  cancel_bill — atomic RPC replacing multi-step JS
-- Wraps bill cancel, stock restore, credit reversal, and loyalty
-- rollback in a single Postgres transaction.
-- ============================================================
CREATE OR REPLACE FUNCTION public.cancel_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill        record;
  v_item        record;
  v_pay_method  text;
  v_curr_bal    numeric;
  v_new_bal     numeric;
  v_curr_pts    numeric;
  v_rolled_pts  numeric;
BEGIN
  -- Lock the bill row
  SELECT b.*, p.method AS pay_method
  INTO v_bill
  FROM public.bills b
  LEFT JOIN public.payments p ON p.bill_id = b.id
  WHERE b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044';
  END IF;

  v_pay_method := v_bill.pay_method;

  -- 1. Mark cancelled
  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  -- 2. Restore stock for every line item
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(
      v_item.product_id,
      v_item.base_units,          -- positive = put back
      'adjustment',
      p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number,
      p_operator_id
    );
  END LOOP;

  -- 3. Reverse credit ledger if credit bill
  IF v_pay_method = 'credit' AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_bill.total_amount), 2);

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'credit',
      v_bill.total_amount, v_new_bal,
      '[REVERSED] Cancelled bill ' || v_bill.bill_number,
      p_operator_id
    );
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- 4. Roll back loyalty points
  IF v_bill.customer_id != 1 AND
     (v_bill.points_added > 0 OR v_bill.points_used > 0)
  THEN
    SELECT loyalty_points INTO v_curr_pts
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_rolled_pts := ROUND(GREATEST(0,
      v_curr_pts - v_bill.points_added + v_bill.points_used
    ), 2);

    UPDATE public.customers
    SET loyalty_points = v_rolled_pts
    WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',   v_bill.bill_number,
      'customer_id',   v_bill.customer_id,
      'total_amount',  v_bill.total_amount,
      'pay_method',    v_pay_method,
      'points_added',  v_bill.points_added,
      'points_used',   v_bill.points_used
    )
  );

  RETURN jsonb_build_object(
    'id',          p_bill_id,
    'bill_number', v_bill.bill_number,
    'status',      'cancelled'
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) TO authenticated;

-- ============================================================
-- SEC-06  restore_bill — atomic RPC replacing multi-step JS
-- ============================================================
CREATE OR REPLACE FUNCTION public.restore_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_pay_method    text;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_restored_status text;
  v_current_stock numeric;
  v_pname         text;
BEGIN
  SELECT b.*, p.method AS pay_method
  INTO v_bill
  FROM public.bills b
  LEFT JOIN public.payments p ON p.bill_id = b.id
  WHERE b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status
      USING ERRCODE = 'P0045';
  END IF;

  v_pay_method := v_bill.pay_method;

  -- 1. Stock availability check before committing anything
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    SELECT COALESCE(SUM(quantity_change), 0), p.name
    INTO v_current_stock, v_pname
    FROM public.stock_movements sm
    JOIN public.products p ON p.id = sm.product_id
    WHERE sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need % to restore',
        v_pname, v_current_stock, v_item.base_units
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- 2. Re-deduct stock
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(
      v_item.product_id,
      -v_item.base_units,
      'adjustment',
      p_bill_id, 'bill',
      'Restored bill ' || v_bill.bill_number,
      p_operator_id
    );
  END LOOP;

  -- 3. Re-apply credit if credit bill
  IF v_pay_method = 'credit' AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_bill.total_amount, 2);

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'debit',
      v_bill.total_amount, v_new_bal,
      '[RESTORED] Bill ' || v_bill.bill_number,
      p_operator_id
    );
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- 4. Re-apply loyalty points
  IF v_bill.customer_id != 1 AND
     (v_bill.points_added > 0 OR v_bill.points_used > 0)
  THEN
    SELECT loyalty_points INTO v_curr_pts
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_restored_pts := ROUND(GREATEST(0,
      v_curr_pts + v_bill.points_added - v_bill.points_used
    ), 2);

    UPDATE public.customers
    SET loyalty_points = v_restored_pts
    WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Restore bill status — credit bills go back to 'paid'
  --    (credit tracking is in credit_ledger, not in bill status)
  UPDATE public.bills
  SET status = 'paid', updated_at = now()
  WHERE id = p_bill_id;

  -- 6. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',  v_bill.bill_number,
      'customer_id',  v_bill.customer_id,
      'total_amount', v_bill.total_amount,
      'pay_method',   v_pay_method
    )
  );

  RETURN jsonb_build_object(
    'id',          p_bill_id,
    'bill_number', v_bill.bill_number,
    'status',      'paid'
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;

-- ============================================================
-- SEC-07  bills.status CHECK — add 'unpaid' value
-- Bills.jsx restore path set status='unpaid' for credit bills.
-- Rather than silently breaking, align the constraint to reality.
-- (cancel_bill and restore_bill RPCs above always use
--  'cancelled' and 'paid' — but the constraint must not block
--  any existing 'unpaid' rows already in the database.)
-- ============================================================
ALTER TABLE public.bills
  DROP CONSTRAINT IF EXISTS bills_status_check;

ALTER TABLE public.bills
  ADD CONSTRAINT bills_status_check
    CHECK (status IN ('paid','unpaid','void','cancelled'));

-- ============================================================
-- SEC-08  Login brute-force protection
-- Tracks failed attempts per username. Blocks login after
-- 10 failures within a 10-minute window.
-- ============================================================
CREATE TABLE IF NOT EXISTS public.login_attempts (
  id          BIGSERIAL PRIMARY KEY,
  username    TEXT NOT NULL,
  attempted_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  succeeded   BOOLEAN NOT NULL DEFAULT false
);

CREATE INDEX IF NOT EXISTS idx_login_attempts_user_time
  ON public.login_attempts (username, attempted_at DESC);

-- RLS: no direct app-layer access; only accessed via SECURITY DEFINER RPC
ALTER TABLE public.login_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.login_attempts FROM authenticated, anon;

-- Replace verify_user_credentials with rate-limited version
CREATE OR REPLACE FUNCTION public.verify_user_credentials(
  p_username text,
  p_password text
)
RETURNS TABLE(
  id        uuid,
  username  text,
  full_name text,
  role      text,
  is_active boolean
)
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_clean_user  text := lower(trim(p_username));
  v_recent_failures int;
  v_profile     record;
  v_matched     boolean := false;
BEGIN
  -- 1. Count recent failures (last 10 minutes)
  SELECT COUNT(*) INTO v_recent_failures
  FROM public.login_attempts
  WHERE username     = v_clean_user
    AND succeeded    = false
    AND attempted_at > now() - interval '10 minutes';

  IF v_recent_failures >= 10 THEN
    -- Log this blocked attempt too so the window keeps sliding
    INSERT INTO public.login_attempts(username, succeeded)
    VALUES (v_clean_user, false);

    RAISE EXCEPTION 'ACCOUNT_LOCKED: too many failed attempts, try again in 10 minutes'
      USING ERRCODE = 'P0060';
  END IF;

  -- 2. Attempt credential check
  SELECT p.id, p.username, p.full_name, p.role, p.is_active,
         (p.password_hash = crypt(p_password, p.password_hash)) AS matched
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

GRANT EXECUTE ON FUNCTION public.verify_user_credentials(text, text) TO anon;
GRANT EXECUTE ON FUNCTION public.verify_user_credentials(text, text) TO authenticated;

-- Periodic cleanup: keep login_attempts table from growing forever.
-- If pg_cron is available, schedule this. Otherwise run manually.
-- SELECT cron.schedule('trt-cleanup-login-attempts', '0 3 * * *',
--   $$ DELETE FROM public.login_attempts WHERE attempted_at < now() - interval '7 days'; $$
-- );
