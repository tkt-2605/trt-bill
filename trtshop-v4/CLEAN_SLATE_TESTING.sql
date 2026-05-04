-- ==============================================================================
-- TRT ShopOS — CLEAN SLATE FOR TESTING
-- 
-- Safely clears all transactional data (bills, orders, cash, stock movements)
-- and deletes all customers and products EXCEPT:
--   1. The staff "users" (profiles are kept intact)
--   2. The "Loose Wrapper" product
--   3. The "Walking Customer" (or Walk-in Customer)
-- ==============================================================================

BEGIN;

-- 1. Clear Logs & Audit
DELETE FROM public.audit_log;
DELETE FROM public.activity_log;

-- 2. Clear Online Orders
DELETE FROM public.payment_gateway_txns;
DELETE FROM public.online_order_events;
DELETE FROM public.online_order_items;
DELETE FROM public.online_orders;

-- 3. Clear POS Billing & Returns
DELETE FROM public.payments;
DELETE FROM public.bill_return_items;
DELETE FROM public.bill_returns;
DELETE FROM public.bill_items;
DELETE FROM public.loyalty_ledger;
DELETE FROM public.credit_ledger;
DELETE FROM public.bills;

-- 4. Clear Quotations
DELETE FROM public.quotation_items;
DELETE FROM public.quotations;

-- 5. Clear Purchases & Suppliers
DELETE FROM public.supplier_ledger;
DELETE FROM public.purchase_order_items;
DELETE FROM public.purchase_orders;
DELETE FROM public.supplier_products;
DELETE FROM public.suppliers;

-- 6. Clear Cash Sessions
DELETE FROM public.cash_movements;
DELETE FROM public.cash_sessions;

-- 7. Clean Stock & Products (Keeping ONLY "Loose Wrapper")
DELETE FROM public.stock_movements 
WHERE product_id NOT IN (SELECT id FROM public.products WHERE name ILIKE '%Loose Wrapper%');

DELETE FROM public.unit_conversions 
WHERE product_id NOT IN (SELECT id FROM public.products WHERE name ILIKE '%Loose Wrapper%');

DELETE FROM public.product_price_tiers 
WHERE product_id NOT IN (SELECT id FROM public.products WHERE name ILIKE '%Loose Wrapper%');

DELETE FROM public.stock_reorder_levels 
WHERE product_id NOT IN (SELECT id FROM public.products WHERE name ILIKE '%Loose Wrapper%');

DELETE FROM public.products 
WHERE name NOT ILIKE '%Loose Wrapper%';

-- Clean up unused categories (Optional, keeps categories associated with Loose Wrapper if any)
DELETE FROM public.categories 
WHERE id NOT IN (SELECT category_id FROM public.products WHERE category_id IS NOT NULL);

-- 8. Clean Customers (Keeping ONLY "Walking Customer")
DELETE FROM public.customer_addresses 
WHERE customer_id NOT IN (SELECT id FROM public.customers WHERE name ILIKE '%Walking%');

DELETE FROM public.customers 
WHERE name NOT ILIKE '%Walking%';

-- 9. Reset Balances for the kept customer just in case
UPDATE public.customers 
SET balance = 0, loyalty_points = 0 
WHERE name ILIKE '%Walking%';

COMMIT;
