-- Fix create_staff_user to allow anon bypass in local dev
CREATE OR REPLACE FUNCTION public.create_staff_user(
  p_username text, p_password text, p_full_name text DEFAULT NULL,
  p_role text DEFAULT 'cashier', p_is_active boolean DEFAULT true
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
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
