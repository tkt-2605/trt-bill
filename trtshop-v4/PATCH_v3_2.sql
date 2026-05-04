-- ============================================================
-- TRT ShopOS  ·  PATCH v3.2
-- Run ONCE, after PATCH_v3_1.sql has been applied.
-- Safe to re-run (OR REPLACE / IF NOT EXISTS throughout).
--
-- Fixes:
--   SEC-17  restore_bill — add FOR UPDATE OF p to stock check (TOCTOU)
--   SEC-09  return_bill RPC — atomic partial return (replaces multi-step JS)
--   SEC-10  clear_credit_bill RPC — atomic bill clearance
--   SEC-11  record_credit_payment RPC — atomic direct customer payment
--   SEC-12  reverse_credit_entry RPC — atomic ledger reversal
--   SEC-13  record_supplier_payment RPC — atomic supplier payment
--   SEC-14  reverse_supplier_entry RPC — atomic supplier ledger reversal
--   SEC-15  receive_purchase_order RPC — atomic PO receive + supplier debit
--   SEC-16  RLS — block direct writes to ledger tables from app layer
-- ============================================================

BEGIN;

-- ============================================================
-- SEC-17  restore_bill — TOCTOU fix in stock pre-check
-- The v3.1 version reads SUM(stock_movements) without locking
-- the product row. A concurrent sale between the check and the
-- deduction can drain stock, letting restore_bill commit a
-- negative balance. Fix: FOR UPDATE OF p, matching
-- create_complete_bill's approach.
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

  -- 1. Stock check — lock product rows to prevent TOCTOU race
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
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need % to restore',
        v_pname, v_current_stock, v_item.base_units
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- 2. Re-deduct stock
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    PERFORM public.adjust_stock(
      v_item.product_id, -v_item.base_units,
      'adjustment', p_bill_id, 'bill',
      'Restored bill ' || v_bill.bill_number, p_operator_id
    );
  END LOOP;

  -- 3. Re-apply credit if credit bill
  IF v_pay_method = 'credit' AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_new_bal := ROUND(v_curr_bal + v_bill.total_amount, 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'debit',
      v_bill.total_amount, v_new_bal,
      '[RESTORED] Bill ' || v_bill.bill_number, p_operator_id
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

  -- 5. Mark paid
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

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
-- SEC-09  return_bill — atomic partial return
-- Replaces the multi-step JS in Bills.jsx handleReturn():
--   bill_returns INSERT → bill_return_items INSERT →
--   adjust_stock loop → credit_ledger INSERT →
--   customers.balance UPDATE
-- All wrapped in one transaction. The caller (Bills.jsx)
-- still handles the cash counter movement (non-financial,
-- non-atomic, acceptable as a best-effort log).
-- ============================================================

CREATE TABLE IF NOT EXISTS public.bill_returns (
  id           BIGSERIAL PRIMARY KEY,
  bill_id      BIGINT NOT NULL REFERENCES public.bills(id),
  return_date  DATE NOT NULL DEFAULT CURRENT_DATE,
  total_refund NUMERIC(12,2) NOT NULL DEFAULT 0,
  notes        TEXT,
  created_by   UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.bill_return_items (
  id                  BIGSERIAL PRIMARY KEY,
  return_id           BIGINT NOT NULL REFERENCES public.bill_returns(id) ON DELETE CASCADE,
  bill_item_id        BIGINT REFERENCES public.bill_items(id) ON DELETE SET NULL,
  product_id          BIGINT NOT NULL REFERENCES public.products(id),
  qty_returned        NUMERIC(12,4) NOT NULL,
  base_units_returned NUMERIC(12,4) NOT NULL,
  refund_amount       NUMERIC(12,2) NOT NULL
);

ALTER TABLE public.bill_returns      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_return_items ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS staff_all ON public.bill_returns;
DROP POLICY IF EXISTS staff_all ON public.bill_return_items;
CREATE POLICY staff_all ON public.bill_returns      FOR SELECT TO authenticated USING (true);
CREATE POLICY staff_all ON public.bill_return_items FOR SELECT TO authenticated USING (true);

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id     bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id uuid    := (p_data->>'operator_id')::uuid;
  v_bill        record;
  v_pay_method  text;
  v_item        jsonb;
  v_total_refund numeric := 0;
  v_return_id   bigint;
  v_curr_bal    numeric;
  v_new_bal     numeric;
BEGIN
  -- Lock bill row
  SELECT b.*, pay.method AS pay_method
  INTO   v_bill
  FROM   public.bills b
  LEFT JOIN public.payments pay ON pay.bill_id = b.id
  WHERE  b.id = v_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046';
  END IF;

  v_pay_method := v_bill.pay_method;

  -- Calculate refund total from items array
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund +
      (v_item->>'refund_amount')::numeric;
  END LOOP;

  IF v_total_refund <= 0 THEN
    RAISE EXCEPTION 'INVALID_REFUND: total refund must be > 0' USING ERRCODE = 'P0047';
  END IF;

  -- 1. Insert return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (
    v_bill_id, CURRENT_DATE,
    ROUND(v_total_refund, 2),
    COALESCE(p_data->>'notes', 'Manual return'),
    v_operator_id
  )
  RETURNING id INTO v_return_id;

  -- 2. Insert return line items + restore stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(
      return_id, bill_item_id, product_id,
      qty_returned, base_units_returned, refund_amount
    ) VALUES (
      v_return_id,
      NULLIF(v_item->>'bill_item_id', '')::bigint,
      (v_item->>'product_id')::bigint,
      (v_item->>'qty_returned')::numeric,
      (v_item->>'base_units_returned')::numeric,
      (v_item->>'refund_amount')::numeric
    );

    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
       (v_item->>'base_units_returned')::numeric,  -- positive = return to stock
      'return_in',
      v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number,
      v_operator_id
    );
  END LOOP;

  -- 3. Reverse credit if credit bill
  IF v_pay_method = 'credit' AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_total_refund), 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount,
      balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, v_bill_id, 'credit',
      ROUND(v_total_refund, 2), v_new_bal,
      '[RETURN] Refund for bill ' || v_bill.bill_number,
      v_operator_id
    );
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number',  v_bill.bill_number,
      'return_id',    v_return_id,
      'total_refund', ROUND(v_total_refund, 2),
      'pay_method',   v_pay_method
    )
  );

  RETURN jsonb_build_object(
    'return_id',    v_return_id,
    'bill_id',      v_bill_id,
    'total_refund', ROUND(v_total_refund, 2)
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;


-- ============================================================
-- SEC-10  clear_credit_bill — atomic bill clearance
-- Replaces Other.jsx Credit.clearBill():
--   read balance → credit_ledger INSERT →
--   customers UPDATE → bills UPDATE
-- ============================================================

CREATE OR REPLACE FUNCTION public.clear_credit_bill(
  p_bill_id      bigint,
  p_pay_type     text,          -- 'cash','upi','bank','card','cheque'
  p_reference    text DEFAULT NULL,
  p_operator_id  uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill     record;
  v_cust     record;
  v_new_bal  numeric;
BEGIN
  -- Lock bill
  SELECT b.*, c.balance AS cust_balance, c.name AS cust_name
  INTO   v_bill
  FROM   public.bills b
  JOIN   public.customers c ON c.id = b.customer_id
  WHERE  b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'paid' THEN
    RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048';
  END IF;
  IF v_bill.customer_id = 1 THEN
    RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049';
  END IF;

  -- Lock customer for balance update
  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

  v_new_bal := ROUND(GREATEST(0, v_cust.balance - v_bill.total_amount), 2);

  INSERT INTO public.credit_ledger(
    customer_id, bill_id, entry_type, amount,
    balance_after, notes, created_by, reference_number
  ) VALUES (
    v_bill.customer_id, p_bill_id, 'credit',
    v_bill.total_amount, v_new_bal,
    'Paid Bill ' || v_bill.bill_number || ' via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END,
    p_operator_id, p_reference
  );

  UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'CLEAR_CREDIT_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',  v_bill.bill_number,
      'amount',       v_bill.total_amount,
      'pay_type',     p_pay_type,
      'customer_id',  v_bill.customer_id
    )
  );

  RETURN jsonb_build_object(
    'bill_id',     p_bill_id,
    'new_balance', v_new_bal,
    'status',      'paid'
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) TO authenticated;


-- ============================================================
-- SEC-11  record_credit_payment — atomic direct payment
-- Replaces Other.jsx Credit.recordPayment():
--   credit_ledger INSERT → customers UPDATE
-- ============================================================

CREATE OR REPLACE FUNCTION public.record_credit_payment(
  p_customer_id  bigint,
  p_amount       numeric,
  p_pay_type     text,
  p_notes        text    DEFAULT NULL,
  p_reference    text    DEFAULT NULL,
  p_operator_id  uuid    DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_curr_bal  numeric;
  v_new_bal   numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: must be > 0' USING ERRCODE = 'P0070';
  END IF;

  -- Lock customer row
  SELECT balance INTO v_curr_bal
  FROM public.customers
  WHERE id = p_customer_id AND is_active = true AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0050';
  END IF;

  IF p_amount > v_curr_bal THEN
    RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE: paying %, balance is %',
      p_amount, v_curr_bal USING ERRCODE = 'P0071';
  END IF;

  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);

  INSERT INTO public.credit_ledger(
    customer_id, entry_type, amount, balance_after,
    notes, created_by, reference_number
  ) VALUES (
    p_customer_id, 'credit', p_amount, v_new_bal,
    COALESCE(p_notes,
      'Payment via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END
    ),
    p_operator_id, p_reference
  );

  UPDATE public.customers
  SET balance    = v_new_bal,
      updated_by = p_operator_id,
      updated_at = now()
  WHERE id = p_customer_id;

  RETURN jsonb_build_object(
    'customer_id', p_customer_id,
    'amount',      p_amount,
    'new_balance', v_new_bal
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.record_credit_payment(bigint,numeric,text,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.record_credit_payment(bigint,numeric,text,text,text,uuid) TO authenticated;


-- ============================================================
-- SEC-12  reverse_credit_entry — atomic ledger reversal
-- Replaces Other.jsx Credit.cancelCreditEntry():
--   read balance → credit_ledger INSERT (reversal) →
--   customers UPDATE → credit_ledger UPDATE (mark cancelled)
-- ============================================================

CREATE OR REPLACE FUNCTION public.reverse_credit_entry(
  p_entry_id    bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_entry    record;
  v_curr_bal numeric;
  v_new_bal  numeric;
  v_change   numeric;
BEGIN
  SELECT * INTO v_entry
  FROM public.credit_ledger WHERE id = p_entry_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0072';
  END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN
    RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0073';
  END IF;

  -- Lock customer
  SELECT balance INTO v_curr_bal
  FROM public.customers WHERE id = v_entry.customer_id FOR UPDATE;

  -- Debit added to balance; credit reduced it. Reversal is the opposite.
  v_change  := CASE WHEN v_entry.entry_type = 'debit'
                    THEN -v_entry.amount
                    ELSE  v_entry.amount
               END;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal + v_change), 2);

  -- Insert reversal entry
  INSERT INTO public.credit_ledger(
    customer_id, entry_type, amount, balance_after, notes, created_by
  ) VALUES (
    v_entry.customer_id,
    CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END,
    v_entry.amount, v_new_bal,
    '[REVERSED] ' || COALESCE(v_entry.notes, ''),
    p_operator_id
  );

  -- Mark original entry cancelled
  UPDATE public.credit_ledger
  SET notes = '[CANCELLED] ' || COALESCE(notes, '')
  WHERE id = p_entry_id;

  UPDATE public.customers
  SET balance    = v_new_bal,
      updated_by = p_operator_id,
      updated_at = now()
  WHERE id = v_entry.customer_id;

  RETURN jsonb_build_object(
    'entry_id',    p_entry_id,
    'new_balance', v_new_bal
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.reverse_credit_entry(bigint,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.reverse_credit_entry(bigint,uuid) TO authenticated;


-- ============================================================
-- SEC-13  record_supplier_payment — atomic supplier payment
-- Replaces Other.jsx Suppliers.recordPayment():
--   supplier_ledger INSERT → suppliers UPDATE
-- ============================================================

CREATE OR REPLACE FUNCTION public.record_supplier_payment(
  p_supplier_id  bigint,
  p_amount       numeric,
  p_pay_type     text,
  p_notes        text  DEFAULT NULL,
  p_reference    text  DEFAULT NULL,
  p_operator_id  uuid  DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_curr_bal  numeric;
  v_new_bal   numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: must be > 0' USING ERRCODE = 'P0070';
  END IF;

  -- Lock supplier row
  SELECT balance INTO v_curr_bal
  FROM public.suppliers WHERE id = p_supplier_id AND is_active = true
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND' USING ERRCODE = 'P0080';
  END IF;
  IF p_amount > v_curr_bal THEN
    RAISE EXCEPTION 'AMOUNT_EXCEEDS_BALANCE: paying %, balance is %',
      p_amount, v_curr_bal USING ERRCODE = 'P0081';
  END IF;

  v_new_bal := ROUND(GREATEST(0, v_curr_bal - p_amount), 2);

  INSERT INTO public.supplier_ledger(
    supplier_id, entry_type, amount, balance_after,
    notes, created_by, reference_number
  ) VALUES (
    p_supplier_id, 'credit', p_amount, v_new_bal,
    COALESCE(p_notes,
      'Payment via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END
    ),
    p_operator_id, p_reference
  );

  UPDATE public.suppliers
  SET balance    = v_new_bal,
      updated_by = p_operator_id
  WHERE id = p_supplier_id;

  RETURN jsonb_build_object(
    'supplier_id', p_supplier_id,
    'amount',      p_amount,
    'new_balance', v_new_bal
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.record_supplier_payment(bigint,numeric,text,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.record_supplier_payment(bigint,numeric,text,text,text,uuid) TO authenticated;


-- ============================================================
-- SEC-14  reverse_supplier_entry — atomic supplier reversal
-- Replaces Other.jsx Suppliers.cancelSupplierEntry():
--   read balance → supplier_ledger INSERT →
--   suppliers UPDATE → supplier_ledger UPDATE
-- ============================================================

CREATE OR REPLACE FUNCTION public.reverse_supplier_entry(
  p_entry_id    bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_entry    record;
  v_curr_bal numeric;
  v_new_bal  numeric;
  v_change   numeric;
BEGIN
  SELECT * INTO v_entry FROM public.supplier_ledger WHERE id = p_entry_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ENTRY_NOT_FOUND' USING ERRCODE = 'P0082';
  END IF;
  IF v_entry.notes LIKE '[REVERSED]%' OR v_entry.notes LIKE '[CANCELLED]%' THEN
    RAISE EXCEPTION 'ENTRY_ALREADY_REVERSED' USING ERRCODE = 'P0083';
  END IF;

  SELECT balance INTO v_curr_bal
  FROM public.suppliers WHERE id = v_entry.supplier_id FOR UPDATE;

  -- credit reduced balance; reversal adds it back. debit raised balance; reversal reduces.
  v_change  := CASE WHEN v_entry.entry_type = 'credit'
                    THEN  v_entry.amount
                    ELSE -v_entry.amount
               END;
  v_new_bal := ROUND(GREATEST(0, v_curr_bal + v_change), 2);

  INSERT INTO public.supplier_ledger(
    supplier_id, entry_type, amount, balance_after, notes, created_by
  ) VALUES (
    v_entry.supplier_id,
    CASE WHEN v_entry.entry_type = 'debit' THEN 'credit' ELSE 'debit' END,
    v_entry.amount, v_new_bal,
    '[REVERSED] ' || COALESCE(v_entry.notes, ''),
    p_operator_id
  );

  UPDATE public.supplier_ledger
  SET notes = '[CANCELLED] ' || COALESCE(notes, '')
  WHERE id = p_entry_id;

  UPDATE public.suppliers
  SET balance    = v_new_bal,
      updated_by = p_operator_id
  WHERE id = v_entry.supplier_id;

  RETURN jsonb_build_object(
    'entry_id',    p_entry_id,
    'new_balance', v_new_bal
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.reverse_supplier_entry(bigint,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.reverse_supplier_entry(bigint,uuid) TO authenticated;


-- ============================================================
-- SEC-15  receive_purchase_order — atomic PO receive
-- Replaces Other.jsx Purchasing.confirmReceive():
--   stock adjust loop → PO UPDATE → supplier_ledger INSERT →
--   suppliers UPDATE → products cost_price UPDATE
-- The cash counter log remains in JS (best-effort, non-financial).
-- ============================================================

CREATE OR REPLACE FUNCTION public.receive_purchase_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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
  -- Lock PO row
  SELECT po.*, s.balance AS supplier_balance
  INTO   v_po
  FROM   public.purchase_orders po
  JOIN   public.suppliers s ON s.id = po.supplier_id
  WHERE  po.id = v_po_id
  FOR UPDATE OF po;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PO_NOT_FOUND: id=%', v_po_id USING ERRCODE = 'P0090';
  END IF;
  IF v_po.status = 'received' THEN
    RAISE EXCEPTION 'PO_ALREADY_RECEIVED' USING ERRCODE = 'P0091';
  END IF;
  IF v_po.status = 'cancelled' THEN
    RAISE EXCEPTION 'PO_CANCELLED: cannot receive a cancelled PO' USING ERRCODE = 'P0092';
  END IF;

  v_total := COALESCE(v_po.total_amount, 0);
  v_paid  := CASE v_pay_type
               WHEN 'paid' THEN v_total
               WHEN 'owed' THEN 0
               ELSE LEAST(v_paid_now, v_total)  -- 'split'
             END;
  v_owed  := v_total - v_paid;

  -- 1. Stock adjustments + cost price update for each item
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_prod_id := (v_item->>'product_id')::bigint;
    v_bpq     := COALESCE((v_item->>'base_unit_qty')::numeric, 1);
    v_base_qty := (v_item->>'qty_ordered')::numeric * v_bpq;

    PERFORM public.adjust_stock(
      v_prod_id, v_base_qty,
      'purchase', v_po_id, 'purchase_order',
      'PO ' || v_po.po_number || ' received',
      v_operator_id
    );

    -- Update product cost price to latest PO unit cost
    DECLARE v_cost_per_base numeric := (v_item->>'unit_cost')::numeric / v_bpq;
    BEGIN
      IF v_cost_per_base > 0 THEN
        UPDATE public.products
        SET cost_price = ROUND(v_cost_per_base, 4),
            updated_at = now()
        WHERE id = v_prod_id;
      END IF;
    END;
  END LOOP;

  -- 2. Mark PO received
  UPDATE public.purchase_orders
  SET status            = 'received',
      payment_status    = v_pay_type,
      received_date     = CURRENT_DATE,
      payment_method    = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_pay_method END,
      reference_number  = CASE WHEN v_pay_type = 'owed' THEN NULL ELSE v_reference  END,
      updated_at        = now()
  WHERE id = v_po_id;

  -- 3. Supplier ledger + balance if anything is owed
  IF v_owed > 0 THEN
    SELECT balance INTO v_curr_bal
    FROM public.suppliers WHERE id = v_po.supplier_id FOR UPDATE;

    v_new_bal := ROUND(v_curr_bal + v_owed, 2);

    INSERT INTO public.supplier_ledger(
      supplier_id, po_id, entry_type, amount, balance_after, notes
    ) VALUES (
      v_po.supplier_id, v_po_id, 'debit', v_owed, v_new_bal,
      CASE v_pay_type
        WHEN 'split' THEN
          'PO ' || v_po.po_number || ' — partial (paid ' || v_paid || ', owed ' || v_owed || ')'
        ELSE
          'PO ' || v_po.po_number || ' — pay later'
      END
    );

    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'RECEIVE_PO', 'purchase_order', v_po_id,
    jsonb_build_object(
      'po_number',   v_po.po_number,
      'supplier_id', v_po.supplier_id,
      'total',       v_total,
      'paid',        v_paid,
      'owed',        v_owed,
      'pay_type',    v_pay_type
    )
  );

  RETURN jsonb_build_object(
    'po_id',    v_po_id,
    'status',   'received',
    'paid',     v_paid,
    'owed',     v_owed
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.receive_purchase_order(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.receive_purchase_order(jsonb) TO authenticated;


-- ============================================================
-- SEC-16  RLS — block direct app-layer writes to ledger tables
--
-- All legitimate mutations now go through SECURITY DEFINER RPCs.
-- The app layer (authenticated role) should never INSERT/UPDATE/DELETE
-- directly into these tables. Reads are still allowed for the UI.
--
-- IMPORTANT: SECURITY DEFINER functions run as the function owner
-- (postgres / supabase_admin), not as `authenticated`, so these
-- policies do NOT block the RPCs above — they only block raw
-- PostgREST calls from the JS client.
-- ============================================================

-- credit_ledger: read-only for authenticated app layer
DROP POLICY IF EXISTS staff_all ON public.credit_ledger;
CREATE POLICY credit_read  ON public.credit_ledger FOR SELECT TO authenticated USING (true);

-- loyalty_ledger: read-only for authenticated app layer
DROP POLICY IF EXISTS staff_all ON public.loyalty_ledger;
CREATE POLICY loyalty_read ON public.loyalty_ledger FOR SELECT TO authenticated USING (true);

-- supplier_ledger: read-only for authenticated app layer
DROP POLICY IF EXISTS staff_all ON public.supplier_ledger;
CREATE POLICY supplier_read ON public.supplier_ledger FOR SELECT TO authenticated USING (true);

-- bill_returns / bill_return_items: read-only (writes via return_bill RPC)
DROP POLICY IF EXISTS staff_all ON public.bill_returns;
DROP POLICY IF EXISTS staff_all ON public.bill_return_items;
CREATE POLICY bill_returns_read      ON public.bill_returns      FOR SELECT TO authenticated USING (true);
CREATE POLICY bill_return_items_read ON public.bill_return_items FOR SELECT TO authenticated USING (true);


COMMIT;

-- ============================================================
-- SUMMARY OF CHANGES
-- ============================================================
--
-- SEC-17  restore_bill now locks product rows (FOR UPDATE OF p)
--         before the stock availability check, closing the TOCTOU
--         race between check and deduction.
--
-- SEC-09  return_bill(jsonb) — full atomic return: inserts
--         bill_returns header, bill_return_items lines, restores
--         stock via adjust_stock(), reverses credit_ledger if
--         credit bill. Bills.jsx handleReturn() reduced to one
--         RPC call + a best-effort cash counter log.
--
-- SEC-10  clear_credit_bill(bill_id, pay_type, ref, op)
--         Locks bill + customer, inserts credit entry, updates
--         balance and bill status atomically.
--
-- SEC-11  record_credit_payment(customer_id, amount, ...)
--         Locks customer, validates amount <= balance, inserts
--         credit entry and updates balance atomically.
--
-- SEC-12  reverse_credit_entry(entry_id, op)
--         Locks customer, computes reversal delta, inserts
--         counter-entry, marks original cancelled — all in one tx.
--
-- SEC-13  record_supplier_payment(supplier_id, amount, ...)
--         Same pattern as SEC-11 but for supplier_ledger.
--
-- SEC-14  reverse_supplier_entry(entry_id, op)
--         Same pattern as SEC-12 but for supplier_ledger.
--
-- SEC-15  receive_purchase_order(jsonb)
--         Locks PO, runs stock adjustments + cost price updates
--         for all items, marks PO received, inserts supplier debit
--         if anything is owed — all in one transaction.
--
-- SEC-16  RLS on credit_ledger, loyalty_ledger, supplier_ledger,
--         bill_returns, bill_return_items changed from FOR ALL
--         to SELECT-only for authenticated. Direct INSERT/UPDATE/
--         DELETE from PostgREST now returns 403. SECURITY DEFINER
--         RPCs are unaffected (they run as owner, not as role).
