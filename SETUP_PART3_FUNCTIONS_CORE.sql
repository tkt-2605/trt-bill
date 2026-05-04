-- ============================================================
-- TRT ShopOS — Part 3: RPC Functions
-- ============================================================

-- ── HELPER: next_bill_number ────────────────────────────────
CREATE OR REPLACE FUNCTION public.next_bill_number(p_yr text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_seq bigint;
BEGIN
  SELECT nextval('public.bill_serial_seq') INTO v_seq;
  RETURN p_yr || '-' || LPAD(v_seq::text, 5, '0');
END; $$;

-- ── HELPER: adjust_stock ────────────────────────────────────
CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_product_id bigint, p_change numeric, p_type text,
  p_ref_id bigint DEFAULT NULL, p_ref_type text DEFAULT NULL,
  p_notes text DEFAULT NULL, p_operator_id uuid DEFAULT NULL,
  p_allow_negative boolean DEFAULT false
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  v_current numeric; v_new numeric; v_tracked boolean; v_pname text;
BEGIN
  SELECT name, is_stock_tracked INTO v_pname, v_tracked FROM public.products WHERE id = p_product_id FOR UPDATE;
  IF v_pname IS NULL THEN RAISE EXCEPTION 'PRODUCT_NOT_FOUND: id=%', p_product_id USING ERRCODE = 'P0050'; END IF;
  SELECT COALESCE(SUM(quantity_change), 0) INTO v_current FROM public.stock_movements WHERE product_id = p_product_id;
  v_new := v_current + p_change;
  IF v_new < 0 AND NOT COALESCE(p_allow_negative, false) AND COALESCE(v_tracked, true) THEN
    RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, change=%, would_be=%', v_pname, v_current, p_change, v_new USING ERRCODE = 'P0001';
  END IF;
  IF COALESCE(v_tracked, true) THEN
    INSERT INTO public.stock_movements(product_id, movement_type, quantity_change, reference_id, reference_type, notes, created_by)
    VALUES (p_product_id, p_type, p_change, p_ref_id, p_ref_type, p_notes, p_operator_id);
  END IF;
  RETURN jsonb_build_object('product_id', p_product_id, 'old_qty', v_current, 'new_qty', v_new, 'change', p_change);
END; $$;

-- ── AUTH: verify_user_credentials ───────────────────────────
CREATE OR REPLACE FUNCTION public.verify_user_credentials(p_username text, p_password text)
RETURNS TABLE(id uuid, username text, full_name text, role text, is_active boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions' AS $$
DECLARE
  v_clean_user text := lower(trim(p_username)); v_recent_failures int; v_profile record; v_matched boolean := false;
BEGIN
  SELECT COUNT(*) INTO v_recent_failures FROM public.login_attempts la
  WHERE la.username = v_clean_user AND la.succeeded = false AND la.attempted_at > now() - interval '10 minutes';
  IF v_recent_failures >= 10 THEN
    INSERT INTO public.login_attempts(username, succeeded) VALUES (v_clean_user, false);
    RAISE EXCEPTION 'ACCOUNT_LOCKED: too many failed attempts' USING ERRCODE = 'P0060';
  END IF;
  SELECT p.id, p.username, p.full_name, p.role, p.is_active,
         (p.password_hash = extensions.crypt(p_password, p.password_hash)) AS matched
  INTO v_profile FROM public.profiles p WHERE p.username = v_clean_user AND p.is_active = true;
  v_matched := COALESCE(v_profile.matched, false);
  INSERT INTO public.login_attempts(username, succeeded) VALUES (v_clean_user, v_matched);
  IF v_matched THEN
    RETURN QUERY SELECT v_profile.id, v_profile.username, v_profile.full_name, v_profile.role, v_profile.is_active;
  END IF;
END; $$;

-- ── AUTH: create_staff_user ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.create_staff_user(
  p_username text, p_password text, p_full_name text DEFAULT NULL,
  p_role text DEFAULT 'cashier', p_is_active boolean DEFAULT true
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_new_id uuid := gen_random_uuid(); v_hash text; v_caller_role text;
BEGIN
  -- ── SECURITY: only active admins may create staff ─────────
  IF auth.uid() IS NOT NULL THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = auth.uid() AND is_active = true;
    IF v_caller_role IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'FORBIDDEN: admin role required' USING ERRCODE = '42501'; END IF;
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

-- ── AUTH: update_staff_user ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.update_staff_user(
  p_id uuid, p_username text, p_full_name text DEFAULT NULL,
  p_role text DEFAULT 'cashier', p_is_active boolean DEFAULT true, p_password text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_hash text; v_caller_role text; v_caller_id uuid;
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NOT NULL THEN
    SELECT role INTO v_caller_role FROM public.profiles WHERE id = v_caller_id AND is_active = true;
    IF v_caller_role IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'FORBIDDEN: admin role required' USING ERRCODE = '42501'; END IF;
  END IF;
  IF p_role NOT IN ('admin','cashier','stock_manager') THEN RAISE EXCEPTION 'Invalid role' USING ERRCODE = 'P0031'; END IF;
  IF EXISTS (SELECT 1 FROM public.profiles WHERE username = lower(trim(p_username)) AND id <> p_id) THEN RAISE EXCEPTION 'Username already exists' USING ERRCODE = '23505'; END IF;
  IF p_password IS NOT NULL AND length(trim(p_password)) > 0 THEN
    IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020'; END IF;
    v_hash := crypt(p_password, gen_salt('bf', 10));
    UPDATE public.profiles SET username=lower(trim(p_username)), full_name=trim(p_full_name), role=p_role, is_active=p_is_active, password_hash=v_hash, updated_at=now() WHERE id=p_id;
  ELSE
    UPDATE public.profiles SET username=lower(trim(p_username)), full_name=trim(p_full_name), role=p_role, is_active=p_is_active, updated_at=now() WHERE id=p_id;
  END IF;
  BEGIN UPDATE auth.users SET email=lower(trim(p_username))||'@staff.trt.internal', updated_at=now() WHERE id=p_id;
  EXCEPTION WHEN OTHERS THEN NULL; END;
  RETURN jsonb_build_object('id', p_id, 'username', lower(trim(p_username)));
END; $$;

-- ── PRODUCT: update_product_atomic ──────────────────────────
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_id bigint; v_conv jsonb; v_tier jsonb;
BEGIN
  v_id := (p_data->>'id')::bigint;
  UPDATE public.products SET
    name=COALESCE(p_data->>'name', name), brand=NULLIF(p_data->>'brand',''),
    barcode=NULLIF(p_data->>'barcode',''), hsn_code=NULLIF(p_data->>'hsn_code',''),
    category_id=CASE WHEN p_data ? 'category_id' THEN NULLIF(p_data->>'category_id','')::bigint ELSE category_id END,
    base_price=COALESCE((p_data->>'base_price')::numeric, base_price),
    cost_price=CASE WHEN p_data->>'cost_price' IS NOT NULL AND p_data->>'cost_price' != '' THEN (p_data->>'cost_price')::numeric ELSE cost_price END,
    discount_ineligible=COALESCE((p_data->>'discount_ineligible')::boolean, discount_ineligible),
    return_ineligible=COALESCE((p_data->>'return_ineligible')::boolean, return_ineligible),
    is_stock_tracked=COALESCE((p_data->>'is_stock_tracked')::boolean, is_stock_tracked),
    tax_rate=CASE WHEN p_data ? 'tax_rate' THEN CASE WHEN p_data->>'tax_rate' IS NOT NULL AND p_data->>'tax_rate' != '' THEN (p_data->>'tax_rate')::numeric ELSE NULL END ELSE tax_rate END,
    updated_at=now()
  WHERE id = v_id;
  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels (product_id, reorder_level) VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE SET reorder_level = EXCLUDED.reorder_level;
  END IF;
  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions','[]'::jsonb)) LOOP
    INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty) VALUES (v_id, v_conv->>'sale_unit', (v_conv->>'base_unit_qty')::numeric);
  END LOOP;
  DELETE FROM public.product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers','[]'::jsonb)) LOOP
    INSERT INTO public.product_price_tiers(product_id, label, min_base_qty, price_per_base_unit)
    VALUES (v_id, v_tier->>'label', (v_tier->>'min_base_qty')::numeric, (v_tier->>'price_per_base_unit')::numeric);
  END LOOP;
  RETURN jsonb_build_object('success', true, 'id', v_id);
END; $$;

-- ── LOYALTY: expire_loyalty_points ──────────────────────────
CREATE OR REPLACE FUNCTION public.expire_loyalty_points()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_cust record;
BEGIN
  FOR v_cust IN SELECT id, loyalty_points FROM public.customers
    WHERE loyalty_points > 0 AND loyalty_points_expiry < NOW() AND is_active = true AND deleted_at IS NULL
  LOOP
    INSERT INTO public.loyalty_ledger(customer_id, entry_type, points_change, balance_after, notes)
    VALUES (v_cust.id, 'expire', -v_cust.loyalty_points, 0, 'Points expired');
    UPDATE public.customers SET loyalty_points = 0, loyalty_points_expiry = NULL WHERE id = v_cust.id;
  END LOOP;
END; $$;

-- ── LOYALTY: get_customer_eligible_spend ────────────────────
CREATE OR REPLACE FUNCTION public.get_customer_eligible_spend(p_customer_id bigint)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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
$function$;

-- ── REGISTERS: get_active_registers ─────────────────────────
CREATE OR REPLACE FUNCTION public.get_active_registers()
RETURNS SETOF store_registers LANGUAGE sql SECURITY DEFINER AS $$
  SELECT * FROM public.store_registers WHERE is_active = true ORDER BY register_name;
$$;

-- ── QUOTATION: create_quotation ─────────────────────────────
CREATE OR REPLACE FUNCTION public.create_quotation(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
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
END; $$;
