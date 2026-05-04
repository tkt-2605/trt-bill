import re

def process_funcs():
    with open('PATCH_v3_3.sql', 'r', encoding='utf-8') as f:
        text = f.read()

    with open('PATCH_v3_1.sql', 'r', encoding='utf-8') as f:
        text_v1 = f.read()
    
    # Try to grab create_complete_bill from v3.3
    m_create = re.search(r"CREATE OR REPLACE FUNCTION public\.create_complete_bill.*?\nEND;\n\$\$;", text, re.DOTALL)
    create_bill = m_create.group(0) if m_create else ""
    
    m_cancel = re.search(r"CREATE OR REPLACE FUNCTION public\.cancel_bill.*?\nEND;\n\$\$;", text, re.DOTALL)
    cancel_bill = m_cancel.group(0) if m_cancel else ""
    
    m_restore = re.search(r"CREATE OR REPLACE FUNCTION public\.restore_bill.*?\nEND;\n\$\$;", text, re.DOTALL)
    restore_bill = m_restore.group(0) if m_restore else ""
    
    m_return = re.search(r"CREATE OR REPLACE FUNCTION public\.return_bill\(.*?\nEND;\n\$\$;", text, re.DOTALL)
    return_bill = m_return.group(0) if m_return else ""
    
    if not return_bill:
        m_return = re.search(r"CREATE OR REPLACE FUNCTION public\.return_bill\(.*?\nEND;\n\$\$;", text_v1, re.DOTALL)
        return_bill = m_return.group(0) if m_return else ""
    
    # Applying patches to the texts
    
    # B-04 & B-01: create_complete_bill
    # Fix B-04:
    bad_credit_block = """    SELECT balance, credit_limit, credit_enforcement
    INTO   v_cust_balance
    FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

    v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement
      INTO   v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN"""
      
    good_credit_block = """    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT balance, credit_limit, credit_enforcement
      INTO   v_cust_balance, v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN"""
    
    create_bill = create_bill.replace(bad_credit_block, good_credit_block)
    
    # Fix B-01
    bad_loyalty = """    IF v_promo.is_active
       AND v_loyalty_mode IN ('earn','points')
       AND v_total >= v_promo.threshold_amount
    THEN
      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);"""
      
    good_loyalty = """    IF v_promo.is_active
       AND v_loyalty_mode IN ('earn','points')
       AND v_total >= v_promo.threshold_amount
    THEN
      IF v_has_credit THEN
        RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT: Cannot earn points when using credit.' USING ERRCODE = 'P0050';
      END IF;
      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);"""
      
    create_bill = create_bill.replace(bad_loyalty, good_loyalty)
    
    # Fix B-02 Cancel Bill
    cancel_bad = """    UPDATE public.customers
    SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
  END IF;"""
  
    cancel_good = """    UPDATE public.customers
    SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
    
    INSERT INTO public.loyalty_ledger(
      customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'cancel_reversal',
      (v_bill.points_used - v_bill.points_added),
      v_rolled_pts,
      '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;"""
    cancel_bill = cancel_bill.replace(cancel_bad, cancel_good)
    
    # Fix B-02 Restore Bill
    restore_bad = """    UPDATE public.customers
    SET loyalty_points = v_restored_pts, loyalty_points_expiry = v_expires
    WHERE id = v_bill.customer_id;
  END IF;"""
    restore_good = """    UPDATE public.customers
    SET loyalty_points = v_restored_pts, loyalty_points_expiry = v_expires
    WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(
      customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'restore_regrant',
      (v_bill.points_added - v_bill.points_used),
      v_restored_pts,
      '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;"""
    restore_bill = restore_bill.replace(restore_bad, restore_good)
    
    # Fix B-03 Return Bill
    return_bad = """  -- 3. Reverse credit proportion
  --    Pro-rate: credit_share = refund * (credit_paid / bill_total)"""
    return_good = """  -- 3.5 Reverse loyalty proportion
  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
        ) VALUES (
          v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
          '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id
        );
        
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  -- 3. Reverse credit proportion
  --    Pro-rate: credit_share = refund * (credit_paid / bill_total)"""
  
    return_bill = return_bill.replace(return_bad, return_good)
    
    header = """-- ==============================================================================
-- TRT ShopOS PATCH v3.4 — Loyalty Hardening & Return Bill Integrity Fixes
-- B-01: create_complete_bill blocks loyalty points if 'credit' payment exists
-- B-02: cancel_bill and restore_bill insert missing loyalty_ledger entries
-- B-03: return_bill proportionally rolls back earned loyalty points into ledger
-- B-04: create_complete_bill combined double SELECT in credit block
-- ==============================================================================

"""
    
    combined = header + create_bill + "\\n\\n" + cancel_bill + "\\n\\n" + restore_bill + "\\n\\n" + return_bill
    combined += "\\n\\n" + "REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;"
    combined += "\\nGRANT EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;\\n"
    
    with open('PATCH_v3_4.sql', 'w', encoding='utf-8') as f:
        f.write(combined.replace('\\n', '\n'))
        
process_funcs()
