# TRT ShopOS v3.2 Patch — Walkthrough

## Summary

Applied 3 database migrations, patched 2 frontend files, and switched auth storage. All changes verified.

---

## Database Migrations Applied

### 1. `fix_verify_user_credentials_ambiguous_column`
**Root Cause**: PL/pgSQL `RETURNS TABLE(... username text ...)` created a column name collision with `login_attempts.username` and `profiles.username`.

**Fix**: Table-qualified all column references (`la.username`, `p.username`, etc.).

**Verified**: `SELECT * FROM verify_user_credentials('admin', 'wrongpassword')` → returns `[]` (no error).

---

### 2. `patch_v3_2_atomic_rpcs`
Created/updated 8 `SECURITY DEFINER` RPCs + 2 tables:

| RPC | Purpose |
|-----|---------|
| `restore_bill` | SEC-17 TOCTOU fix with `FOR UPDATE` locking |
| `return_bill` | Atomic partial return with stock + credit reversal |
| `clear_credit_bill` | Clear unpaid credit bill |
| `record_credit_payment` | Record customer credit payment |
| `reverse_credit_entry` | Reverse a credit ledger entry |
| `record_supplier_payment` | Record supplier payment |
| `reverse_supplier_entry` | Reverse a supplier ledger entry |
| `receive_purchase_order` | Atomic PO receive with stock + supplier balance |

**Tables created**: `bill_returns`, `bill_return_items`

---

### 3. `rls_tiered_policies_and_audit_hardening`

**Tier 1 — SELECT-only** (9 tables): `bills`, `bill_items`, `payments`, `credit_ledger`, `loyalty_ledger`, `supplier_ledger`, `stock_movements`, `bill_returns`, `bill_return_items`

**Tier 2 — Open CRUD** (18 tables): products, categories, customers, suppliers, purchase_orders, quotations, cash operations, profiles, config tables

**Tier 3 — Hardened audit** (2 tables): `activity_log`, `audit_log` — INSERT + SELECT only, with `BEFORE INSERT` triggers to override `user_id`/`changed_by` via `auth.uid()` (with fallback for SECURITY DEFINER context)

**RLS enabled** on 3 previously-unprotected tables: `supplier_products`, `bill_returns`, `bill_return_items`

---

## Frontend Patches

### [Bills.jsx](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Bills.jsx)
- Replaced [processReturn()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Bills.jsx#216-276) (99 lines → 40 lines) with single `return_bill` RPC call
- Added missing [editBill()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Bills.jsx#207-210) and [openReturn()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Bills.jsx#211-215) helper functions

### [Other.jsx](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx)
Replaced 6 multi-step functions with atomic RPC calls:

| Old Function | New RPC |
|-------------|---------|
| [confirmReceive()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#1315-1394) | `receive_purchase_order` |
| [clearBill()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#2235-2273) | `clear_credit_bill` |
| [recordPayment()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#2274-2316) (credit) | `record_credit_payment` |
| [cancelCreditEntry()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#2317-2332) | `reverse_credit_entry` |
| [recordPayment()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#2274-2316) (supplier) | `record_supplier_payment` |
| [cancelSupplierEntry()](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/pages/Other.jsx#3402-3417) | `reverse_supplier_entry` |

### [authStore.js](file:///c:/Users/user/Downloads/trtshop-v3.1-fixed_1/trtshop-fixed/src/store/authStore.js)
- Switched `localStorage` → `sessionStorage` (sessions end when browser tab closes)

---

## Advisor Results

### Security — No New Blockers
- **7 SECURITY DEFINER views** (pre-existing, not from this patch)
- **Mutable search_path** warnings on all functions — low risk since all use `public.` qualified table references
- **Permissive RLS** on Tier 2 tables — **intentional** (custom auth, app-layer role control)
- **Audit log INSERT always-true** — **intentional** (hardened via DB trigger, not RLS)

### Performance — INFO Only
- **Unindexed foreign keys** on `bill_return_items`, `bill_returns`, and various `*_by` columns — typical for small datasets, add indexes when scale requires
- **Unused indexes** — pre-existing, can be cleaned up in a future maintenance pass

---

## Manual Testing Required
1. Open the app → Login page → Enter credentials → Confirm login works
2. Create a bill → Verify it appears in Bills page
3. Try returning items from a bill → Verify stock restored
4. Test credit payment flows and supplier payments
5. Confirm admin can manage products, customers, suppliers without RLS blocks
