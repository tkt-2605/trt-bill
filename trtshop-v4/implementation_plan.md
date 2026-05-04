# TRT ShopOS v3.2 — Patch + RLS Relaxation + Login Fix

Fix the critical login bug, apply v3.2 DB RPCs, relax RLS policies for operational flexibility while keeping financial tables locked down, apply frontend patches, and do a production readiness review.

## Root Cause: Login "Ambiguous Username"

The `verify_user_credentials` PL/pgSQL function declares `RETURNS TABLE(... username text ...)`. Inside the function body, queries like `WHERE username = v_clean_user` are ambiguous — PostgreSQL can't tell if `username` refers to the return-table output column or the `login_attempts.username` / `profiles.username` table column. Fix: table-qualify all column references (e.g. `la.username`, `p.username`).

---

## Proposed Changes

### 1. Database — Fix `verify_user_credentials` (CRITICAL)

#### [MODIFY] verify_user_credentials RPC (via migration)

Table-qualify all ambiguous column references. The function source will prefix `login_attempts` columns with `la.` and `profiles` columns with `p.`.

---

### 2. Database — Apply v3.2 RPCs

#### [MODIFY] via migration: PATCH_v3_2.sql

Apply all RPCs from the patch file as a single migration:
- `restore_bill` (SEC-17 TOCTOU fix)
- `return_bill` (SEC-09 atomic partial return)
- `clear_credit_bill` (SEC-10)
- `record_credit_payment` (SEC-11)
- `reverse_credit_entry` (SEC-12)
- `record_supplier_payment` (SEC-13)
- `reverse_supplier_entry` (SEC-14)
- `receive_purchase_order` (SEC-15)
- Create `bill_returns` + `bill_return_items` tables
- SEC-16 ledger RLS (read-only for authenticated)

---

### 3. Database — RLS Relaxation Strategy

Per the user's requirements, RLS should be:

**Keep strict (RPC-only write, SELECT-only for app layer):**
- `credit_ledger` — SELECT only
- `loyalty_ledger` — SELECT only
- `supplier_ledger` — SELECT only
- `stock_movements` — SELECT only (writes via `adjust_stock` RPC)
- `payments` — SELECT only (writes via `create_complete_bill` RPC)
- `bill_returns` / `bill_return_items` — SELECT only (writes via `return_bill` RPC)

**Keep open CRUD (`FOR ALL USING(true) WITH CHECK(true)`):**
- `products`, `categories`, `unit_conversions`, `product_price_tiers` — shop catalog management
- `customers`, `customer_addresses` — customer management
- `suppliers`, `supplier_products` — supplier management
- `bills`, `bill_items` — read access + writes via RPC (keep open for reads/updates to status)
- `purchase_orders`, `purchase_order_items` — PO creation/editing
- `quotations`, `quotation_items` — quote management
- `cash_sessions`, `cash_movements` — cash counter operations
- `activity_log`, `audit_log` — logging (inserts from app)
- `profiles` — user management
- `promo_settings` — loyalty config
- `stock_reorder_levels` — inventory config
- `login_attempts` — auth logging
- `online_orders`, `online_order_items`, `online_order_events`, `payment_gateway_txns`

**Enable RLS on tables currently missing it:**
- `supplier_products` (rls_enabled=false) → enable + add `staff_all` policy
- `bill_returns` (rls_enabled=false) → enable + SELECT-only policy  
- `bill_return_items` (rls_enabled=false) → enable + SELECT-only policy

---

### 4. Frontend — Apply Patches

#### [MODIFY] [Bills.jsx](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Bills.jsx)
Replace `handleReturn()` with RPC-backed version from patch.

#### [MODIFY] [Other.jsx](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx)
Replace 5 functions with RPC-backed versions:
- `Credit.clearBill()` → `clear_credit_bill` RPC
- `Credit.recordPayment()` → `record_credit_payment` RPC
- `Credit.cancelCreditEntry()` → `reverse_credit_entry` RPC
- `Suppliers.recordPayment()` → `record_supplier_payment` RPC
- `Suppliers.cancelSupplierEntry()` → `reverse_supplier_entry` RPC
- `Purchasing.confirmReceive()` → `receive_purchase_order` RPC

#### [MODIFY] [authStore.js](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/store/authStore.js)
Switch persist storage from `localStorage` to `sessionStorage`.

---

## Verification Plan

### Automated (via Supabase MCP)
1. After applying login fix migration, run `SELECT * FROM verify_user_credentials('admin', 'test')` — should return empty (not error)
2. Run Supabase security advisor → check for missing RLS, exposed endpoints
3. Run Supabase performance advisor → check for index issues
4. Verify all new RPCs exist: query `pg_proc` for all function names
5. Verify RLS policies: query `pg_policies` to confirm ledger tables are SELECT-only and operational tables are open

### Manual (User)
1. Open the app in browser → navigate to `/login` → enter username and password → confirm login works without "ambiguous" errors
2. Test creating a bill, managing products/customers — should not be blocked by RLS
3. Test credit/supplier operations — should work via the new RPC calls
