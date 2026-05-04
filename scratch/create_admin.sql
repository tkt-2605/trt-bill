DO $$
DECLARE
  v_user_id uuid := gen_random_uuid();
  v_pass_hash text := crypt('admin123', gen_salt('bf', 10));
BEGIN
  INSERT INTO auth.users (
    id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, 
    created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous
  ) VALUES (
    v_user_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 
    'admin@staff.trt.internal', '', now(), now(), now(), 
    '{"provider":"custom","providers":["custom"]}'::jsonb, '{"username":"admin"}'::jsonb, false, false
  );

  INSERT INTO public.profiles (id, username, full_name, role, is_active, password_hash)
  VALUES (v_user_id, 'admin', 'Administrator', 'admin', true, v_pass_hash);
END $$;
