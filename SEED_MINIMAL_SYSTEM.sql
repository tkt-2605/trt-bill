-- SEED_MINIMAL_SYSTEM.sql
-- This script initializes the database with mandatory system records.

-- 1. Create the Walk-in Customer (Mandatory ID 1)
INSERT INTO public.customers (id, name, phone, credit_limit, balance, credit_enforcement, is_active)
VALUES (1, 'Walk-in Customer', '0000000000', 0, 0, 'hard', true)
ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, phone = EXCLUDED.phone;

-- 2. Create the Loose Item Wrapper (Mandatory ID 1)
-- Including the system barcode 'LOOSE-ITEM-SYS' for quick POS access.
INSERT INTO public.products (id, name, barcode, base_unit, base_price, is_stock_tracked, is_active)
VALUES (1, 'Loose item wrapper', 'LOOSE-ITEM-SYS', 'piece', 0, false, true)
ON CONFLICT (id) DO UPDATE SET barcode = EXCLUDED.barcode;

-- 3. Create the Default Register
INSERT INTO public.store_registers (register_name, is_active)
VALUES ('COUNTER 1', true)
ON CONFLICT DO NOTHING;

-- 4. Configure System Settings (Loose Product & Loyalty)
INSERT INTO public.promo_settings (id, loose_product_id, is_active, threshold_amount, discount_percent, points_earn_rate)
VALUES (1, 1, true, 5000, 5, 5)
ON CONFLICT (id) DO UPDATE SET loose_product_id = EXCLUDED.loose_product_id;

-- 5. Create the Admin User
-- This RPC handles both the auth.users and public.profiles record.
-- Default credentials: admin / admin123
SELECT public.create_staff_user('admin', 'admin123', 'System Administrator', 'admin');
