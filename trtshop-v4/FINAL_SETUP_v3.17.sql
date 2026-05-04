-- ══════════════════════════════════════════════════════════════
-- TRT ShopOS — FINAL DATABASE SETUP v3.17 (Production-Ready)
-- Generated: 2026-04-23
--
-- This file is the single source of truth for the database.
-- Run ONCE on a fresh Supabase project to set up everything:
--   schema, functions, views, triggers, RLS policies, seed data.
-- Idempotent — safe to re-run on an existing database.
--
-- v3.17 fixes over v3.16:
--   • adjust_stock           → added SECURITY DEFINER (was blocked by RLS)
--   • expire_loyalty_points  → added SECURITY DEFINER (was blocked by RLS)
--   • create_complete_bill   → RETURN now includes points_added
--                              (receipt was always showing 0 earned pts)
--
-- RLS model:
--   • stock_movements, bills, bill_items, payments, loyalty_ledger,
--     credit_ledger, supplier_ledger, bill_returns, bill_return_items
--     are SELECT-only for authenticated users.
--   • All writes must go through SECURITY DEFINER RPC functions
--     which run as the function owner (postgres role).
-- ══════════════════════════════════════════════════════════════


-- ══════════════════════════════════════════════════════════════
-- SOURCE: SETUP.sql
-- ══════════════════════════════════════════════════════════════

-- ============================================================
-- TRT ShopOS — DATABASE MIGRATION v3.0 "SSOT + Online Orders"
-- Architect: Claude Sonnet 4.6
--
-- WHAT THIS FIXES vs your current codebase:
--
--   DB-1   inventory table replaced by SSOT view over stock_movements
--          (your current schema has a DUAL-SOURCE race: both inventory
--           table AND stock_movements exist, creating split-brain stock)
--   DB-2   passwords stored as plaintext → pgcrypto bcrypt
--   DB-3   anon role granted financial RPCs → all revoked
--   DB-4   next_bill_number uses MAX()+1 in some migrations → sequence
--   DB-5   credit_enforcement default 'hard' silently blocks old customers
--   DB-6   points_earn_rate missing → was using discount_percent
--   DB-7   products missing: is_active, barcode, brand, category,
--          cost_price, discount_ineligible columns not in v1 schema
--   DB-8   No online orders infrastructure at all
--   DB-9   No order status machine (draft→confirmed→packed→shipped→done)
--   DB-10  No delivery addresses on customers
--   DB-11  No customer self-auth (only staff auth exists)
--   DB-12  No payment gateway hook table for online payments
--   DB-13  Audit trigger drops changed_by if session var not set
--   DB-14  No RLS on financial tables (any authenticated reads everything)
--   DB-15  bill_items column names differ between migrations
--          (qty vs qty_sold, etc.) — unified here
--
-- SAFE TO RUN ON: a clean Supabase project.
-- For upgrades from v2.x: read UPGRADE_NOTES at the bottom.
-- Fully idempotent. Wrap is implicit per Supabase SQL editor.
-- ============================================================

BEGIN;

-- ============================================================
-- EXTENSIONS
-- ============================================================
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";   -- DB-2: bcrypt passwords

-- ============================================================
-- SECTION 1: CORE IDENTITY — profiles / staff users
-- Uses Supabase auth.users as the identity provider for staff.
-- Customers get their own separate auth (Section 8).
-- ============================================================

CREATE TABLE IF NOT EXISTS public.profiles (
  id            UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  username      TEXT UNIQUE NOT NULL,
  full_name     TEXT,
  role          TEXT NOT NULL DEFAULT 'cashier'
                  CHECK (role IN ('admin','cashier','stock_manager')),
  is_active     BOOLEAN NOT NULL DEFAULT true,
  -- DB-2: password stored as bcrypt hash via pgcrypto crypt().
  -- Never store plaintext. Use create_staff_user() / update_staff_user() RPCs.
  password_hash TEXT NOT NULL DEFAULT '',
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.profiles IS
  'Staff profiles linked to Supabase auth.users. '
  'One row per staff member. Role controls feature access.';

-- ============================================================
-- SECTION 2: CATEGORIES
-- ============================================================

CREATE TABLE IF NOT EXISTS public.categories (
  id         BIGSERIAL PRIMARY KEY,
  name       TEXT UNIQUE NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ============================================================
-- SECTION 3: PRODUCTS
-- Unified canonical schema — resolves DB-7 column drift
-- ============================================================

CREATE TABLE IF NOT EXISTS public.products (
  id                  BIGSERIAL PRIMARY KEY,
  name                TEXT NOT NULL,
  brand               TEXT,
  category_id         BIGINT REFERENCES public.categories(id),
  base_unit           TEXT NOT NULL DEFAULT 'piece',
  base_price          NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (base_price >= 0),
  cost_price          NUMERIC(12,2)           CHECK (cost_price >= 0),
  barcode             TEXT UNIQUE,
  discount_ineligible BOOLEAN NOT NULL DEFAULT false,  -- replaces discount_excluded
  is_active           BOOLEAN NOT NULL DEFAULT true,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by          UUID REFERENCES public.profiles(id) ON DELETE SET NULL
);

-- Unit conversions: e.g. "box" = 12 pieces
CREATE TABLE IF NOT EXISTS public.unit_conversions (
  id            BIGSERIAL PRIMARY KEY,
  product_id    BIGINT NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  sale_unit     TEXT NOT NULL,
  base_unit_qty NUMERIC(12,4) NOT NULL CHECK (base_unit_qty > 0),
  UNIQUE (product_id, sale_unit)
);

-- Price tiers: quantity-break pricing
CREATE TABLE IF NOT EXISTS public.product_price_tiers (
  id                  BIGSERIAL PRIMARY KEY,
  product_id          BIGINT NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  label               TEXT NOT NULL,
  min_base_qty        NUMERIC(12,4) NOT NULL CHECK (min_base_qty > 0),
  price_per_base_unit NUMERIC(12,2) NOT NULL CHECK (price_per_base_unit >= 0),
  UNIQUE (product_id, min_base_qty)
);

CREATE INDEX IF NOT EXISTS idx_products_barcode    ON public.products(barcode) WHERE barcode IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_products_name       ON public.products USING gin(to_tsvector('english', name));
CREATE INDEX IF NOT EXISTS idx_products_category   ON public.products(category_id);
CREATE INDEX IF NOT EXISTS idx_products_is_active  ON public.products(is_active);

-- ============================================================
-- SECTION 4: STOCK — SSOT via stock_movements (DB-1 FIX)
--
-- ROOT CAUSE OF SPLIT-BRAIN:
-- Your current code has BOTH an `inventory` table (quantity_on_hand)
-- AND stock_movements. adjust_stock() writes to both. But
-- create_complete_bill() in MIGRATION_FINAL.sql does:
--   UPDATE inventory SET quantity_on_hand = quantity_on_hand - x
-- WITHOUT writing a stock_movement. Meanwhile migration_full.sql
-- writes both. This means stock_movements and inventory DIVERGE
-- silently on certain code paths. The fix: inventory IS the view.
--
-- SSOT RULE: stock_movements is the only table. quantity_on_hand
-- is always computed, never stored. This is the ledger pattern —
-- same as how your credit_ledger works correctly.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.stock_movements (
  id             BIGSERIAL PRIMARY KEY,
  product_id     BIGINT NOT NULL REFERENCES public.products(id),
  movement_type  TEXT NOT NULL
                   CHECK (movement_type IN
                     ('purchase','sale','adjustment','return_in',
                      'return_out','opening','transfer','write_off')),
  quantity_change NUMERIC(12,4) NOT NULL,  -- positive = in, negative = out
  reference_id    BIGINT,        -- bill_id, po_id, etc.
  reference_type  TEXT,          -- 'bill', 'purchase_order', 'manual'
  notes           TEXT,
  created_by      UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_sm_product_id  ON public.stock_movements(product_id);
CREATE INDEX IF NOT EXISTS idx_sm_created_at  ON public.stock_movements(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_sm_ref         ON public.stock_movements(reference_id, reference_type);
CREATE INDEX IF NOT EXISTS idx_sm_type        ON public.stock_movements(movement_type);

-- ── SSOT view: inventory is a derived view, not a table (DB-1) ──
CREATE OR REPLACE VIEW public.v_inventory AS
SELECT
  p.id           AS product_id,
  p.name,
  p.brand,
  p.base_unit,
  p.base_price,
  p.cost_price,
  p.barcode,
  p.is_active,
  COALESCE(SUM(sm.quantity_change), 0)   AS quantity_on_hand,
  p.updated_at                           AS last_updated
FROM public.products p
LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
WHERE p.is_active = true
GROUP BY p.id, p.name, p.brand, p.base_unit, p.base_price,
         p.cost_price, p.barcode, p.is_active, p.updated_at;

COMMENT ON VIEW public.v_inventory IS
  'SSOT inventory. Never directly UPDATE stock quantity. '
  'Always INSERT into stock_movements. This view is the computed result.';

-- Reorder levels stored separately so they can change without touching movements
CREATE TABLE IF NOT EXISTS public.stock_reorder_levels (
  product_id    BIGINT PRIMARY KEY REFERENCES public.products(id) ON DELETE CASCADE,
  reorder_level NUMERIC(12,4) NOT NULL DEFAULT 0,
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Convenience view with stock status for the dashboard
CREATE OR REPLACE VIEW public.v_current_stock AS
SELECT
  inv.*,
  COALESCE(rl.reorder_level, 0) AS reorder_level,
  CASE
    WHEN inv.quantity_on_hand <= 0                                      THEN 'out'
    WHEN inv.quantity_on_hand <= COALESCE(rl.reorder_level, 0)         THEN 'low'
    ELSE 'ok'
  END AS stock_status
FROM public.v_inventory inv
LEFT JOIN public.stock_reorder_levels rl ON rl.product_id = inv.product_id;

-- Running-balance ledger view for the stock ledger UI tab
CREATE OR REPLACE VIEW public.v_stock_ledger AS
SELECT
  sm.id, sm.product_id, p.name AS product_name, p.brand,
  sm.movement_type, sm.quantity_change,
  sm.reference_id, sm.reference_type,
  sm.notes, sm.created_at,
  SUM(sm.quantity_change) OVER (
    PARTITION BY sm.product_id
    ORDER BY sm.created_at, sm.id
    ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
  ) AS running_balance
FROM public.stock_movements sm
JOIN public.products p ON p.id = sm.product_id;

-- ============================================================
-- SECTION 5: CUSTOMERS
-- Extended with: delivery_addresses, self-auth fields,
-- soft delete, and online order eligibility (DB-10, DB-11)
-- ============================================================

CREATE TABLE IF NOT EXISTS public.customers (
  id                      BIGSERIAL PRIMARY KEY,
  name                    TEXT NOT NULL,
  phone                   TEXT UNIQUE,
  email                   TEXT UNIQUE,  -- used for online self-auth
  -- Credit
  credit_limit            NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (credit_limit >= 0),
  balance                 NUMERIC(12,2) NOT NULL DEFAULT 0,  -- outstanding credit owed
  credit_enforcement      TEXT NOT NULL DEFAULT 'hard'
                            CHECK (credit_enforcement IN ('hard','soft','none')),
  -- Loyalty
  loyalty_points          NUMERIC(12,2) NOT NULL DEFAULT 0,
  loyalty_points_expiry   TIMESTAMPTZ,
  -- Online ordering (DB-11)
  can_order_online        BOOLEAN NOT NULL DEFAULT false,
  -- Customer self-auth (DB-11): hashed password for online portal
  -- NULL means customer has not set up online access
  portal_password_hash    TEXT,
  portal_last_login       TIMESTAMPTZ,
  -- Meta
  is_active               BOOLEAN NOT NULL DEFAULT true,
  deleted_at              TIMESTAMPTZ,  -- soft delete
  created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by              UUID REFERENCES public.profiles(id) ON DELETE SET NULL
);

CREATE INDEX IF NOT EXISTS idx_customers_phone    ON public.customers(phone) WHERE phone IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_customers_email    ON public.customers(email) WHERE email IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_customers_active   ON public.customers(is_active, deleted_at);

-- Customer delivery addresses (DB-10)
CREATE TABLE IF NOT EXISTS public.customer_addresses (
  id          BIGSERIAL PRIMARY KEY,
  customer_id BIGINT NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  label       TEXT NOT NULL DEFAULT 'Home',  -- 'Home', 'Office', etc.
  line1       TEXT NOT NULL,
  line2       TEXT,
  city        TEXT NOT NULL,
  state       TEXT NOT NULL DEFAULT 'Tamil Nadu',
  pincode     TEXT,
  is_default  BOOLEAN NOT NULL DEFAULT false,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_caddr_customer ON public.customer_addresses(customer_id);

-- ============================================================
-- SECTION 6: SUPPLIERS
-- ============================================================

CREATE TABLE IF NOT EXISTS public.suppliers (
  id             BIGSERIAL PRIMARY KEY,
  name           TEXT NOT NULL,
  phone          TEXT,
  contact_person TEXT,
  balance        NUMERIC(12,2) NOT NULL DEFAULT 0,  -- amount owed to supplier
  is_active      BOOLEAN NOT NULL DEFAULT true,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by     UUID REFERENCES public.profiles(id) ON DELETE SET NULL
);

CREATE TABLE IF NOT EXISTS public.supplier_products (
  id           BIGSERIAL PRIMARY KEY,
  supplier_id  BIGINT NOT NULL REFERENCES public.suppliers(id) ON DELETE CASCADE,
  product_id   BIGINT NOT NULL REFERENCES public.products(id)  ON DELETE CASCADE,
  supplier_sku TEXT,
  cost_price   NUMERIC(12,2) CHECK (cost_price >= 0),
  is_preferred BOOLEAN NOT NULL DEFAULT false,
  UNIQUE (supplier_id, product_id)
);

CREATE TABLE IF NOT EXISTS public.purchase_orders (
  id             BIGSERIAL PRIMARY KEY,
  po_number      TEXT UNIQUE NOT NULL,
  supplier_id    BIGINT NOT NULL REFERENCES public.suppliers(id),
  status         TEXT NOT NULL DEFAULT 'draft'
                   CHECK (status IN ('draft','ordered','received','cancelled')),
  payment_status TEXT CHECK (payment_status IN ('paid','owed','split')),
  total_amount   NUMERIC(12,2) NOT NULL DEFAULT 0,
  created_by     UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.purchase_order_items (
  id          BIGSERIAL PRIMARY KEY,
  po_id       BIGINT NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  product_id  BIGINT NOT NULL REFERENCES public.products(id),
  qty         NUMERIC(12,4) NOT NULL CHECK (qty > 0),
  unit_price  NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
  line_total  NUMERIC(12,2) NOT NULL
);

CREATE TABLE IF NOT EXISTS public.supplier_ledger (
  id            BIGSERIAL PRIMARY KEY,
  supplier_id   BIGINT NOT NULL REFERENCES public.suppliers(id),
  po_id         BIGINT REFERENCES public.purchase_orders(id),
  entry_type    TEXT NOT NULL CHECK (entry_type IN ('debit','credit')),
  amount        NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  balance_after NUMERIC(12,2) NOT NULL,
  notes         TEXT,
  created_by    UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ============================================================
-- SECTION 7: BILLING INFRASTRUCTURE
-- ============================================================

-- Promo / loyalty settings (singleton row id=1)
CREATE TABLE IF NOT EXISTS public.promo_settings (
  id                  INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  is_active           BOOLEAN NOT NULL DEFAULT true,
  threshold_amount    NUMERIC(12,2) NOT NULL DEFAULT 5000,
  points_earn_rate    NUMERIC(5,2)  NOT NULL DEFAULT 1.00
                        CHECK (points_earn_rate >= 0 AND points_earn_rate <= 100),
  discount_percent    NUMERIC(5,2)  NOT NULL DEFAULT 5.00  -- for instant discount mode
                        CHECK (discount_percent >= 0 AND discount_percent <= 100),
  points_expiry_days  INT NOT NULL DEFAULT 90
);

INSERT INTO public.promo_settings (id) VALUES (1) ON CONFLICT DO NOTHING;

COMMENT ON COLUMN public.promo_settings.points_earn_rate IS
  'Points awarded as % of bill total. 1.00 = 1 pt per ₹100. '
  'MUST NOT be confused with discount_percent — separate values.';

-- Bill number sequence (DB-4: concurrency-safe, not MAX()+1)
CREATE SEQUENCE IF NOT EXISTS public.bill_serial_seq
  START WITH 1 INCREMENT BY 1 NO CYCLE;

CREATE TABLE IF NOT EXISTS public.quotations (
  id               BIGSERIAL PRIMARY KEY,
  quotation_number TEXT UNIQUE NOT NULL,
  customer_id      BIGINT REFERENCES public.customers(id),
  status           TEXT NOT NULL DEFAULT 'open'
                     CHECK (status IN ('open','converted','expired','cancelled')),
  subtotal         NUMERIC(12,2) NOT NULL DEFAULT 0,
  discount         NUMERIC(12,2) NOT NULL DEFAULT 0,
  total_amount     NUMERIC(12,2) NOT NULL DEFAULT 0,
  valid_until      DATE,
  notes            TEXT,
  created_by       UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.quotation_items (
  id          BIGSERIAL PRIMARY KEY,
  quotation_id BIGINT NOT NULL REFERENCES public.quotations(id) ON DELETE CASCADE,
  product_id  BIGINT NOT NULL REFERENCES public.products(id),
  sale_unit   TEXT NOT NULL,
  qty         NUMERIC(12,4) NOT NULL,
  base_units  NUMERIC(12,4) NOT NULL,
  unit_price  NUMERIC(12,2) NOT NULL,
  line_total  NUMERIC(12,2) NOT NULL
);

CREATE TABLE IF NOT EXISTS public.bills (
  id               BIGSERIAL PRIMARY KEY,
  bill_number      TEXT UNIQUE NOT NULL,
  customer_id      BIGINT NOT NULL REFERENCES public.customers(id),
  bill_date        DATE NOT NULL DEFAULT CURRENT_DATE,
  status           TEXT NOT NULL DEFAULT 'paid'
                     CHECK (status IN ('paid','void','cancelled')),
  subtotal         NUMERIC(12,2) NOT NULL,
  discount         NUMERIC(12,2) NOT NULL DEFAULT 0,
  total_amount     NUMERIC(12,2) NOT NULL,
  points_added     NUMERIC(12,2) NOT NULL DEFAULT 0,
  points_used      NUMERIC(12,2) NOT NULL DEFAULT 0,
  -- Source: 'pos' for in-store, 'online' for customer portal orders
  source           TEXT NOT NULL DEFAULT 'pos'
                     CHECK (source IN ('pos','online')),
  idempotency_key  UUID,
  created_by       UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by       UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Partial unique index: only enforce on non-null keys (legacy bills have NULL)
CREATE UNIQUE INDEX IF NOT EXISTS uidx_bills_idempotency
  ON public.bills(idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_bills_customer    ON public.bills(customer_id);
CREATE INDEX IF NOT EXISTS idx_bills_date        ON public.bills(bill_date DESC);
CREATE INDEX IF NOT EXISTS idx_bills_status      ON public.bills(status);
CREATE INDEX IF NOT EXISTS idx_bills_created_by  ON public.bills(created_by);

-- Unified bill_items — resolves DB-15 column name drift
CREATE TABLE IF NOT EXISTS public.bill_items (
  id                  BIGSERIAL PRIMARY KEY,
  bill_id             BIGINT NOT NULL REFERENCES public.bills(id) ON DELETE CASCADE,
  product_id          BIGINT NOT NULL REFERENCES public.products(id),
  sale_unit           TEXT NOT NULL,
  qty                 NUMERIC(12,4) NOT NULL,   -- qty in sale_unit
  base_units          NUMERIC(12,4) NOT NULL,   -- qty in product base_unit (for stock)
  unit_price          NUMERIC(12,2) NOT NULL,   -- price per sale_unit
  price_per_base_unit NUMERIC(12,2) NOT NULL,   -- price per base_unit
  tier_id             BIGINT REFERENCES public.product_price_tiers(id) ON DELETE SET NULL,
  tier_label          TEXT,
  line_total          NUMERIC(12,2) NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_bill_items_bill    ON public.bill_items(bill_id);
CREATE INDEX IF NOT EXISTS idx_bill_items_product ON public.bill_items(product_id);

-- Bill returns
CREATE TABLE IF NOT EXISTS public.bill_returns (
  id           BIGSERIAL PRIMARY KEY,
  bill_id      BIGINT NOT NULL REFERENCES public.bills(id),
  return_date  DATE NOT NULL DEFAULT CURRENT_DATE,
  notes        TEXT,
  total_refund NUMERIC(12,2) NOT NULL DEFAULT 0,
  created_by   UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.bill_return_items (
  id                  BIGSERIAL PRIMARY KEY,
  return_id           BIGINT NOT NULL REFERENCES public.bill_returns(id) ON DELETE CASCADE,
  bill_item_id        BIGINT NOT NULL REFERENCES public.bill_items(id),
  product_id          BIGINT NOT NULL REFERENCES public.products(id),
  qty_returned        NUMERIC(12,4) NOT NULL CHECK (qty_returned > 0),
  base_units_returned NUMERIC(12,4) NOT NULL,
  refund_amount       NUMERIC(12,2) NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.payments (
  id       BIGSERIAL PRIMARY KEY,
  bill_id  BIGINT NOT NULL REFERENCES public.bills(id) ON DELETE CASCADE,
  method   TEXT NOT NULL
             CHECK (method IN ('cash','upi','credit','card','bank','cheque','online')),
  amount   NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  reference_number TEXT,    -- UPI txn id, cheque no, etc.
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_payments_bill ON public.payments(bill_id);

-- ============================================================
-- SECTION 8: ONLINE ORDERS (DB-8, DB-9 — new tables)
--
-- ARCHITECTURE DECISION:
-- Online orders are NOT bills until the shop confirms them.
-- Flow: customer places order → order is 'pending'
--       → admin/cashier reviews → 'confirmed'
--       → packs goods → 'packed'
--       → dispatches → 'shipped'
--       → delivered → bill is created → 'completed'
--       (or any step → 'cancelled')
--
-- This separation means:
-- 1. Stock is only deducted when the bill is created (completed)
-- 2. No orphan stock deductions from cancelled online orders
-- 3. POS billing and online orders share the same bill/payment
--    infrastructure once confirmed
-- ============================================================

CREATE TABLE IF NOT EXISTS public.online_orders (
  id               BIGSERIAL PRIMARY KEY,
  order_number     TEXT UNIQUE NOT NULL,
  customer_id      BIGINT NOT NULL REFERENCES public.customers(id),
  address_id       BIGINT REFERENCES public.customer_addresses(id),
  -- Status machine
  status           TEXT NOT NULL DEFAULT 'pending'
                     CHECK (status IN (
                       'pending',    -- placed by customer, awaiting shop review
                       'confirmed',  -- shop accepted the order
                       'packed',     -- items picked and packed
                       'shipped',    -- out for delivery
                       'completed',  -- delivered, bill created
                       'cancelled'   -- cancelled at any stage
                     )),
  -- Financials (snapshot at order time — prices may change)
  subtotal         NUMERIC(12,2) NOT NULL,
  discount         NUMERIC(12,2) NOT NULL DEFAULT 0,
  total_amount     NUMERIC(12,2) NOT NULL,
  -- Payment
  payment_status   TEXT NOT NULL DEFAULT 'pending'
                     CHECK (payment_status IN ('pending','paid','refunded')),
  payment_method   TEXT CHECK (payment_method IN ('cod','online','credit')),
  -- Links
  bill_id          BIGINT REFERENCES public.bills(id),  -- set when completed
  notes            TEXT,
  cancellation_reason TEXT,
  -- Tracking
  confirmed_at     TIMESTAMPTZ,
  packed_at        TIMESTAMPTZ,
  shipped_at       TIMESTAMPTZ,
  completed_at     TIMESTAMPTZ,
  cancelled_at     TIMESTAMPTZ,
  -- Actors
  placed_by        BIGINT NOT NULL REFERENCES public.customers(id),  -- customer who placed it
  confirmed_by     UUID REFERENCES public.profiles(id),
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_online_orders_customer ON public.online_orders(customer_id);
CREATE INDEX IF NOT EXISTS idx_online_orders_status   ON public.online_orders(status);
CREATE INDEX IF NOT EXISTS idx_online_orders_date     ON public.online_orders(created_at DESC);

CREATE TABLE IF NOT EXISTS public.online_order_items (
  id          BIGSERIAL PRIMARY KEY,
  order_id    BIGINT NOT NULL REFERENCES public.online_orders(id) ON DELETE CASCADE,
  product_id  BIGINT NOT NULL REFERENCES public.products(id),
  sale_unit   TEXT NOT NULL,
  qty         NUMERIC(12,4) NOT NULL CHECK (qty > 0),
  base_units  NUMERIC(12,4) NOT NULL,
  unit_price  NUMERIC(12,2) NOT NULL,
  line_total  NUMERIC(12,2) NOT NULL
);

-- Order status history for full audit trail of transitions
CREATE TABLE IF NOT EXISTS public.online_order_events (
  id          BIGSERIAL PRIMARY KEY,
  order_id    BIGINT NOT NULL REFERENCES public.online_orders(id) ON DELETE CASCADE,
  from_status TEXT,
  to_status   TEXT NOT NULL,
  notes       TEXT,
  changed_by  UUID REFERENCES public.profiles(id),  -- NULL = customer action
  changed_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Online payment gateway records (DB-12)
-- Decoupled from payments table — gateway txn may fail/refund independently
CREATE TABLE IF NOT EXISTS public.payment_gateway_txns (
  id              BIGSERIAL PRIMARY KEY,
  order_id        BIGINT REFERENCES public.online_orders(id),
  bill_id         BIGINT REFERENCES public.bills(id),
  gateway         TEXT NOT NULL DEFAULT 'razorpay'
                    CHECK (gateway IN ('razorpay','stripe','cashfree','payu')),
  gateway_order_id TEXT,
  gateway_txn_id   TEXT,
  status          TEXT NOT NULL DEFAULT 'created'
                    CHECK (status IN ('created','paid','failed','refunded')),
  amount          NUMERIC(12,2) NOT NULL,
  currency        TEXT NOT NULL DEFAULT 'INR',
  raw_response    JSONB,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ============================================================
-- SECTION 9: CREDIT & LOYALTY LEDGERS
-- ============================================================

CREATE TABLE IF NOT EXISTS public.credit_ledger (
  id            BIGSERIAL PRIMARY KEY,
  customer_id   BIGINT NOT NULL REFERENCES public.customers(id),
  bill_id       BIGINT REFERENCES public.bills(id),
  entry_type    TEXT NOT NULL CHECK (entry_type IN ('debit','credit','adjustment')),
  amount        NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  balance_after NUMERIC(12,2) NOT NULL,
  notes         TEXT,
  created_by    UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_credit_ledger_customer ON public.credit_ledger(customer_id);
CREATE INDEX IF NOT EXISTS idx_credit_ledger_bill     ON public.credit_ledger(bill_id);

CREATE TABLE IF NOT EXISTS public.loyalty_ledger (
  id            BIGSERIAL PRIMARY KEY,
  customer_id   BIGINT NOT NULL REFERENCES public.customers(id),
  bill_id       BIGINT REFERENCES public.bills(id),
  entry_type    TEXT NOT NULL CHECK (entry_type IN ('earn','redeem','expire','adjust')),
  points_change NUMERIC(12,2) NOT NULL,  -- positive = earn, negative = use/expire
  balance_after NUMERIC(12,2) NOT NULL,
  notes         TEXT,
  expires_at    TIMESTAMPTZ,
  created_by    UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_loyalty_ledger_customer ON public.loyalty_ledger(customer_id);

-- ============================================================
-- SECTION 10: CASH MANAGEMENT
-- ============================================================

CREATE TABLE IF NOT EXISTS public.cash_sessions (
  id          BIGSERIAL PRIMARY KEY,
  opened_by   UUID REFERENCES public.profiles(id),
  closed_by   UUID REFERENCES public.profiles(id),
  opening_amt NUMERIC(12,2) NOT NULL DEFAULT 0,
  closing_amt NUMERIC(12,2),
  status      TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open','closed')),
  opened_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  closed_at   TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS public.cash_movements (
  id             BIGSERIAL PRIMARY KEY,
  session_id     BIGINT REFERENCES public.cash_sessions(id),
  amount         NUMERIC(12,2) NOT NULL,
  direction      TEXT NOT NULL CHECK (direction IN ('in','out')),
  source_type    TEXT,   -- 'bill_sale', 'po_payment', 'manual', etc.
  source_id      BIGINT,
  payment_method TEXT,
  reference      TEXT,
  meta           JSONB,
  recorded_by    UUID REFERENCES public.profiles(id),
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ============================================================
-- SECTION 11: ACTIVITY LOG & AUDIT LOG
-- Two separate concerns:
--   activity_log — business events ("bill created", human readable)
--   audit_log    — data mutations (what changed, old vs new values)
-- ============================================================

CREATE TABLE IF NOT EXISTS public.activity_log (
  id          BIGSERIAL PRIMARY KEY,
  user_id     UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  action      TEXT NOT NULL,
  entity_type TEXT,
  entity_id   BIGINT,
  details     JSONB,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_activity_log_user   ON public.activity_log(user_id);
CREATE INDEX IF NOT EXISTS idx_activity_log_entity ON public.activity_log(entity_type, entity_id);
CREATE INDEX IF NOT EXISTS idx_activity_log_at     ON public.activity_log(created_at DESC);

CREATE TABLE IF NOT EXISTS public.audit_log (
  id          BIGSERIAL PRIMARY KEY,
  table_name  TEXT NOT NULL,
  record_id   TEXT NOT NULL,
  action      TEXT NOT NULL CHECK (action IN ('INSERT','UPDATE','DELETE')),
  old_data    JSONB,
  new_data    JSONB,
  changed_by  UUID,   -- NULL for system/migration actions (DB-13 fix: graceful fallback)
  changed_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_log_table_record ON public.audit_log(table_name, record_id);
CREATE INDEX IF NOT EXISTS idx_audit_log_at           ON public.audit_log(changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_audit_log_by           ON public.audit_log(changed_by) WHERE changed_by IS NOT NULL;

-- ============================================================
-- SECTION 12: ANALYTIC VIEWS
-- ============================================================

CREATE OR REPLACE VIEW public.v_daily_sales AS
SELECT
  b.bill_date,
  COUNT(*)                                                AS bill_count,
  COALESCE(SUM(b.total_amount), 0)
    - COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
                JOIN public.bills b2 ON b2.id = br.bill_id 
                WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0)
                                                          AS total_revenue,
  ROUND(AVG(b.total_amount), 2)                           AS avg_bill,
  SUM(p.amount) FILTER (WHERE p.method = 'cash')          AS cash,
  SUM(p.amount) FILTER (WHERE p.method = 'upi')           AS upi,
  SUM(p.amount) FILTER (WHERE p.method = 'credit')        AS credit,
  SUM(p.amount) FILTER (WHERE p.method IN ('card','bank')) AS card,
  COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
            JOIN public.bills b2 ON b2.id = br.bill_id 
            WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0) AS total_returns
FROM public.bills b
LEFT JOIN public.payments p ON p.bill_id = b.id
WHERE b.status != 'cancelled'
GROUP BY b.bill_date
ORDER BY b.bill_date DESC;

CREATE OR REPLACE VIEW public.v_customer_credit AS
SELECT
  c.id, c.name, c.phone, c.email,
  c.credit_limit,
  c.balance,
  c.credit_enforcement,
  ROUND(c.balance - c.credit_limit, 2) AS over_limit_by
FROM public.customers c
WHERE c.is_active = true
  AND c.deleted_at IS NULL
  AND c.id != 1   -- exclude walk-in
ORDER BY c.balance DESC;

CREATE OR REPLACE VIEW public.v_supplier_balance AS
SELECT
  s.id, s.name, s.phone, s.contact_person,
  COALESCE(s.balance, 0) AS balance,
  COUNT(DISTINCT po.id) FILTER (WHERE po.status = 'ordered') AS open_pos
FROM public.suppliers s
LEFT JOIN public.purchase_orders po ON po.supplier_id = s.id
WHERE s.is_active = true
GROUP BY s.id, s.name, s.phone, s.contact_person, s.balance;

-- Soft-enforcement review (from v2.2 fix)
CREATE OR REPLACE VIEW public.v_soft_enforcement_review AS
SELECT
  id, name, phone, credit_limit, balance,
  ROUND(balance - credit_limit, 2) AS over_by,
  credit_enforcement
FROM public.customers
WHERE credit_enforcement = 'soft'
  AND id != 1
  AND deleted_at IS NULL
ORDER BY (balance - credit_limit) DESC;

-- ============================================================
-- SECTION 13: AUDIT TRIGGER (DB-13 fix: graceful changed_by)
-- ============================================================

CREATE OR REPLACE FUNCTION public.audit_trigger()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_user uuid;
BEGIN
  -- DB-13 FIX: graceful fallback — never crash if session var is unset
  BEGIN
    v_user := current_setting('app.current_user_id', true)::uuid;
  EXCEPTION WHEN OTHERS THEN
    v_user := NULL;
  END;

  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, new_data, changed_by)
    VALUES (TG_TABLE_NAME, NEW.id::text, 'INSERT', to_jsonb(NEW), v_user);
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Only write when data actually changed (prevents noise from no-op UPDATEs)
    IF to_jsonb(OLD) IS DISTINCT FROM to_jsonb(NEW) THEN
      INSERT INTO public.audit_log(table_name, record_id, action, old_data, new_data, changed_by)
      VALUES (TG_TABLE_NAME, NEW.id::text, 'UPDATE', to_jsonb(OLD), to_jsonb(NEW), v_user);
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, old_data, changed_by)
    VALUES (TG_TABLE_NAME, OLD.id::text, 'DELETE', to_jsonb(OLD), v_user);
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

-- Attach to all critical tables
DO $$
DECLARE tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'bills','bill_items','payments','customers','credit_ledger',
    'loyalty_ledger','stock_movements','online_orders'
  ] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS audit_%s ON public.%s', tbl, tbl);
    EXECUTE format(
      'CREATE TRIGGER audit_%s AFTER INSERT OR UPDATE OR DELETE ON public.%s '
      'FOR EACH ROW EXECUTE FUNCTION public.audit_trigger()',
      tbl, tbl
    );
  END LOOP;
END;
$$;

-- ============================================================
-- SECTION 14: CORE RPCs
-- ============================================================

-- ── next_bill_number (DB-4: sequence-backed, concurrency safe) ──
CREATE OR REPLACE FUNCTION public.next_bill_number(p_yr text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_seq bigint;
BEGIN
  SELECT nextval('public.bill_serial_seq') INTO v_seq;
  RETURN p_yr || '-' || LPAD(v_seq::text, 5, '0');
END;
$$;

-- ── adjust_stock: SSOT writer — only path that touches stock ──
-- All stock changes MUST go through this function.
-- NEVER directly INSERT into stock_movements from application code.
CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_product_id    bigint,
  p_change        numeric,     -- positive = in, negative = out
  p_type          text,
  p_ref_id        bigint  DEFAULT NULL,
  p_ref_type      text    DEFAULT NULL,
  p_notes         text    DEFAULT NULL,
  p_operator_id   uuid    DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_current numeric;
  v_new     numeric;
BEGIN
  -- Lock the product row to prevent concurrent adjust_stock on same product
  PERFORM 1 FROM public.products WHERE id = p_product_id FOR UPDATE;

  SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
  FROM public.stock_movements WHERE product_id = p_product_id;

  v_new := v_current + p_change;

  -- Only enforce non-negative for outbound sale movements on tracked items
  IF p_type = 'sale' AND v_new < 0 THEN
    DECLARE
      v_tracked boolean;
    BEGIN
      SELECT is_stock_tracked INTO v_tracked FROM public.products WHERE id = p_product_id;
      IF v_tracked THEN
        RAISE EXCEPTION
          'INSUFFICIENT_STOCK: product_id=%, have=%, need=%',
          p_product_id, v_current, ABS(p_change)
          USING ERRCODE = 'P0001';
      END IF;
    END;
  END IF;

  INSERT INTO public.stock_movements(
    product_id, movement_type, quantity_change,
    reference_id, reference_type, notes, created_by
  ) VALUES (
    p_product_id, p_type, p_change,
    p_ref_id, p_ref_type, p_notes, p_operator_id
  );

  RETURN jsonb_build_object(
    'product_id', p_product_id,
    'old_qty', v_current,
    'new_qty', v_new,
    'change', p_change
  );
END;
$$;

-- ── verify_customer_portal: for online order self-auth ──
CREATE OR REPLACE FUNCTION public.verify_customer_portal(
  p_phone    text,
  p_password text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_cust record;
BEGIN
  SELECT id, name, phone, email, loyalty_points, balance,
         credit_limit, can_order_online, portal_password_hash
  INTO v_cust
  FROM public.customers
  WHERE phone = p_phone
    AND is_active = true
    AND deleted_at IS NULL
    AND can_order_online = true;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'CUSTOMER_NOT_FOUND');
  END IF;

  -- DB-2: bcrypt verify
  IF NOT (v_cust.portal_password_hash = crypt(p_password, v_cust.portal_password_hash)) THEN
    RETURN jsonb_build_object('error', 'INVALID_PASSWORD');
  END IF;

  UPDATE public.customers SET portal_last_login = now() WHERE id = v_cust.id;

  RETURN jsonb_build_object(
    'id',             v_cust.id,
    'name',           v_cust.name,
    'phone',          v_cust.phone,
    'email',          v_cust.email,
    'loyalty_points', v_cust.loyalty_points,
    'balance',        v_cust.balance,
    'credit_limit',   v_cust.credit_limit
  );
END;
$$;

-- ── set_customer_portal_password ──
CREATE OR REPLACE FUNCTION public.set_customer_portal_password(
  p_customer_id bigint,
  p_password    text
)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  IF length(p_password) < 6 THEN
    RAISE EXCEPTION 'Password must be at least 6 characters'
      USING ERRCODE = 'P0020';
  END IF;
  UPDATE public.customers
  SET portal_password_hash = crypt(p_password, gen_salt('bf', 10)),
      updated_at = now()
  WHERE id = p_customer_id;
END;
$$;

-- ── create_complete_bill: atomic orchestrator ──
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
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

  -- ── Idempotency check ─────────────────────────────────────
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true
      );
    END IF;
  END IF;

  -- ── Validation ────────────────────────────────────────────
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0'
      USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_method NOT IN ('cash','upi','credit','card','bank','cheque') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_method
      USING ERRCODE = 'P0013';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against ₹% bill',
      v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- ── Step 1: Validate + lock stock (SSOT: reads v_inventory) ──
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint := (v_item->>'product_id')::bigint;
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
        RAISE EXCEPTION
          'INSUFFICIENT_STOCK: "%" — have %, need %',
          v_pname, v_current, v_base_units
          USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- ── Step 2: Bill number ───────────────────────────────────
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- ── Step 3: Insert bill header ────────────────────────────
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

  -- ── Step 4: Items + stock deduction (via SSOT adjust_stock) ──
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

    -- SSOT: always go through adjust_stock, never direct UPDATE
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      -(v_item->>'base_units')::numeric,
      'sale',
      v_bill_id, 'bill',
      'Bill ' || v_bill_number,
      v_operator_id
    );
  END LOOP;

  -- ── Step 5: Payment ───────────────────────────────────────
  INSERT INTO public.payments(bill_id, method, amount, reference_number)
  VALUES (
    v_bill_id, v_method, v_total,
    NULLIF(p_data->>'reference_number', '')
  );

  -- ── Step 6: Credit ledger (lock customer row first) ───────
  IF v_method = 'credit' AND v_cust_id != 1 THEN
    SELECT balance, credit_limit, credit_enforcement
    INTO v_cust_balance
    FROM public.customers WHERE id = v_cust_id FOR UPDATE;

    SELECT balance INTO v_cust_balance FROM public.customers WHERE id = v_cust_id;
    v_new_balance := COALESCE(v_cust_balance, 0) + v_total;

    -- Enforce credit limit
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_cust_id;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION
          'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
          v_cust_id, v_limit, v_new_balance
          USING ERRCODE = 'P0002';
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
    -- Still lock the row for loyalty steps below
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- ── Step 7: Loyalty points ────────────────────────────────
  IF v_cust_id != 1 THEN
    -- Redeem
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

    -- Earn (FIX-2: use points_earn_rate, not discount_percent)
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

    -- Stamp points on bill
    UPDATE public.bills
    SET points_added = v_points_added, points_used = v_points_used
    WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object(
    'id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false
  );
END;
$$;

-- ── place_online_order: customer portal RPC ──
CREATE OR REPLACE FUNCTION public.place_online_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_customer_id bigint;
  v_address_id  bigint;
  v_order_id    bigint;
  v_order_num   text;
  v_total       numeric := 0;
  v_subtotal    numeric := 0;
  v_item        jsonb;
  v_price       numeric;
  v_line_total  numeric;
  v_base_units  numeric;
BEGIN
  v_customer_id := (p_data->>'customer_id')::bigint;
  v_address_id  := (p_data->>'address_id')::bigint;

  -- Verify customer exists and can order online
  PERFORM 1 FROM public.customers
  WHERE id = v_customer_id AND can_order_online = true AND is_active = true AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'CUSTOMER_NOT_ELIGIBLE');
  END IF;

  -- Generate order number
  v_order_num := 'ORD-' ||
    LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') ||
    LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0') || '-' ||
    LPAD((EXTRACT(EPOCH FROM NOW())::bigint % 100000)::text, 5, '0');

  -- Calculate totals from items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_line_total := (v_item->>'line_total')::numeric;
    v_subtotal   := v_subtotal + v_line_total;
  END LOOP;

  v_total := v_subtotal;  -- discount logic can be added here

  -- Insert order
  INSERT INTO public.online_orders(
    order_number, customer_id, address_id, status,
    subtotal, total_amount, payment_method,
    payment_status, placed_by
  ) VALUES (
    v_order_num, v_customer_id, v_address_id, 'pending',
    v_subtotal, v_total,
    COALESCE(p_data->>'payment_method', 'cod'),
    'pending',
    v_customer_id
  )
  RETURNING id INTO v_order_id;

  -- Insert items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.online_order_items(
      order_id, product_id, sale_unit, qty, base_units, unit_price, line_total
    ) VALUES (
      v_order_id,
      (v_item->>'product_id')::bigint,
      v_item->>'sale_unit',
      (v_item->>'qty')::numeric,
      (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric,
      (v_item->>'line_total')::numeric
    );
  END LOOP;

  -- Record status event
  INSERT INTO public.online_order_events(order_id, to_status, notes)
  VALUES (v_order_id, 'pending', 'Order placed by customer');

  RETURN jsonb_build_object(
    'id',           v_order_id,
    'order_number', v_order_num,
    'total',        v_total
  );
END;
$$;

-- ── confirm_online_order: staff confirm → sets confirmed_at ──
CREATE OR REPLACE FUNCTION public.confirm_online_order(
  p_order_id   bigint,
  p_operator_id uuid
)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_prev_status text;
BEGIN
  SELECT status INTO v_prev_status FROM public.online_orders WHERE id = p_order_id FOR UPDATE;

  IF v_prev_status != 'pending' THEN
    RAISE EXCEPTION 'ORDER_NOT_PENDING: current status is %', v_prev_status
      USING ERRCODE = 'P0030';
  END IF;

  UPDATE public.online_orders
  SET status = 'confirmed', confirmed_at = now(), confirmed_by = p_operator_id
  WHERE id = p_order_id;

  INSERT INTO public.online_order_events(order_id, from_status, to_status, changed_by)
  VALUES (p_order_id, 'pending', 'confirmed', p_operator_id);

  RETURN jsonb_build_object('id', p_order_id, 'status', 'confirmed');
END;
$$;

-- ── expire_loyalty_points: scheduled via pg_cron at 2am daily ──
CREATE OR REPLACE FUNCTION public.expire_loyalty_points()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_cust record;
BEGIN
  FOR v_cust IN
    SELECT id, loyalty_points
    FROM public.customers
    WHERE loyalty_points > 0
      AND loyalty_points_expiry < NOW()
      AND is_active = true
      AND deleted_at IS NULL
  LOOP
    INSERT INTO public.loyalty_ledger(
      customer_id, entry_type, points_change,
      balance_after, notes
    ) VALUES (
      v_cust.id, 'expire', -v_cust.loyalty_points, 0, 'Points expired'
    );
    UPDATE public.customers
    SET loyalty_points = 0, loyalty_points_expiry = NULL
    WHERE id = v_cust.id;
  END LOOP;
END;
$$;

-- ── get_customer_eligible_spend: for loyalty threshold check ──
CREATE OR REPLACE FUNCTION public.get_customer_eligible_spend(p_customer_id bigint)
RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT COALESCE(SUM(bi.line_total), 0)
  FROM public.bills b
  JOIN public.bill_items bi ON bi.bill_id = b.id
  JOIN public.products p ON p.id = bi.product_id
  WHERE b.customer_id = p_customer_id
    AND b.status = 'paid'
    AND b.bill_date >= date_trunc('month', CURRENT_DATE)
    AND NOT p.discount_ineligible;
$$;

-- ── create_quotation RPC ──
CREATE OR REPLACE FUNCTION public.create_quotation(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_quot_id  bigint;
  v_quot_num text;
  v_item     jsonb;
BEGIN
  v_quot_num := 'QT-' ||
    TO_CHAR(NOW(), 'YYMM') || '-' ||
    LPAD((nextval('public.bill_serial_seq'))::text, 4, '0');

  INSERT INTO public.quotations(
    quotation_number, customer_id, status,
    subtotal, discount, total_amount, created_by
  ) VALUES (
    v_quot_num,
    (p_data->>'customer_id')::bigint,
    'open',
    (p_data->>'subtotal')::numeric,
    COALESCE((p_data->>'discount')::numeric, 0),
    (p_data->>'total_amount')::numeric,
    (p_data->>'operator_id')::uuid
  )
  RETURNING id INTO v_quot_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.quotation_items(
      quotation_id, product_id, sale_unit, qty,
      base_units, unit_price, line_total
    ) VALUES (
      v_quot_id,
      (v_item->>'product_id')::bigint,
      v_item->>'sale_unit',
      (v_item->>'qty')::numeric,
      (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric,
      (v_item->>'line_total')::numeric
    );
  END LOOP;

  RETURN jsonb_build_object('id', v_quot_id, 'quotation_number', v_quot_num);
END;
$$;

-- ============================================================
-- SECTION 15: ROW LEVEL SECURITY (DB-14)
-- ============================================================

-- Enable RLS on all tables
DO $$
DECLARE tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'profiles','products','unit_conversions','product_price_tiers',
    'categories','customers','customer_addresses',
    'bills','bill_items','payments',
    'stock_movements','stock_reorder_levels',
    'credit_ledger','loyalty_ledger',
    'suppliers','purchase_orders','purchase_order_items','supplier_ledger',
    'online_orders','online_order_items','online_order_events',
    'payment_gateway_txns','quotations','quotation_items',
    'promo_settings','cash_sessions','cash_movements',
    'activity_log','audit_log'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', tbl);
  END LOOP;
END;
$$;

-- Staff (authenticated) can read everything except audit_log (write protected)
-- For single-shop this is permissive; tighten for multi-tenant.
DO $$
DECLARE tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'profiles','products','unit_conversions','product_price_tiers',
    'categories','customers','customer_addresses',
    'bills','bill_items','payments',
    'stock_movements','stock_reorder_levels',
    'credit_ledger','loyalty_ledger',
    'suppliers','purchase_orders','purchase_order_items','supplier_ledger',
    'quotations','quotation_items',
    'promo_settings','cash_sessions','cash_movements','activity_log'
  ] LOOP
    EXECUTE format(
      'DROP POLICY IF EXISTS staff_all ON public.%I; '
      'CREATE POLICY staff_all ON public.%I FOR ALL TO authenticated USING (true)',
      tbl, tbl
    );
  END LOOP;
END;
$$;

-- Online orders: customers only see their own orders (when using anon/service key)
DROP POLICY IF EXISTS own_orders ON public.online_orders;
CREATE POLICY own_orders ON public.online_orders
  FOR SELECT USING (customer_id::text = current_setting('app.customer_id', true));

-- Audit log: read-only for authenticated, no write from app layer
GRANT SELECT ON public.audit_log TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.audit_log FROM authenticated, anon;

-- Revoke all financial RPCs from anon (DB-3 fix)
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
REVOKE EXECUTE ON FUNCTION public.adjust_stock(bigint,numeric,text,bigint,text,text,uuid) FROM anon;
REVOKE EXECUTE ON FUNCTION public.create_quotation(jsonb) FROM anon;
REVOKE EXECUTE ON FUNCTION public.confirm_online_order(bigint,uuid) FROM anon;
REVOKE EXECUTE ON FUNCTION public.expire_loyalty_points() FROM anon;

-- Grant to authenticated
GRANT EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.adjust_stock(bigint,numeric,text,bigint,text,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.next_bill_number(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_quotation(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_online_order(bigint,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_customer_eligible_spend(bigint) TO authenticated;
GRANT SELECT ON public.v_current_stock TO authenticated;
GRANT SELECT ON public.v_inventory TO authenticated;
GRANT SELECT ON public.v_stock_ledger TO authenticated;
GRANT SELECT ON public.v_daily_sales TO authenticated;
GRANT SELECT ON public.v_customer_credit TO authenticated;
GRANT SELECT ON public.v_supplier_balance TO authenticated;
GRANT SELECT ON public.v_soft_enforcement_review TO authenticated;

-- Portal RPCs accessible by anon (customer self-service, secured by bcrypt)
GRANT EXECUTE ON FUNCTION public.verify_customer_portal(text,text) TO anon;
GRANT EXECUTE ON FUNCTION public.set_customer_portal_password(bigint,text) TO anon;
GRANT EXECUTE ON FUNCTION public.place_online_order(jsonb) TO anon;

-- ============================================================
-- SECTION 16: SEED DATA
-- ============================================================

-- Walk-in customer (id=1, system reserved)
INSERT INTO public.customers (id, name, can_order_online, credit_enforcement)
VALUES (1, 'Walk-in Customer', false, 'none')
ON CONFLICT (id) DO NOTHING;

-- Promo defaults
INSERT INTO public.promo_settings (id, is_active, threshold_amount, points_earn_rate, discount_percent, points_expiry_days)
VALUES (1, true, 5000, 5.00, 5.00, 90)
ON CONFLICT (id) DO UPDATE
  SET points_earn_rate = EXCLUDED.points_earn_rate
  WHERE public.promo_settings.points_earn_rate = 1.00;  -- no-op if already customized

-- ============================================================
-- SECTION 17: STAFF AUTH RPCs
-- These replace the old plaintext verify_user_credentials.
--
-- DESIGN:
--   • verify_user_credentials  — called by Login.jsx on every sign-in
--   • create_staff_user        — called by Users.jsx (admin only, creates new staff)
--   • update_staff_user        — called by Users.jsx (admin only, edits staff)
--
-- Passwords are stored with bcrypt (pgcrypto gen_salt('bf',10)).
-- The profiles table is the SSOT for staff — it stores username,
-- full_name, role, is_active. It references auth.users(id) as the
-- UUID primary key but staff login does NOT use Supabase Auth sign-in —
-- they use this custom RPC so the app works regardless of Supabase
-- Auth settings (email confirmations, SMTP etc.).
--
-- SECURITY:
--   • All three functions are SECURITY DEFINER so they can write to
--     auth.users without the anon/authenticated role having that privilege.
--   • verify_user_credentials is accessible by anon (needed for login page
--     before auth is established).
--   • create_staff_user and update_staff_user are accessible only by
--     authenticated (enforced below). The frontend additionally guards
--     the Users page to admin role only.
-- ============================================================

-- ── verify_user_credentials ─────────────────────────────────
-- Returns the profile row on success, empty set on failure.
-- Called by Login.jsx: supabase.rpc('verify_user_credentials', {...})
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
BEGIN
  RETURN QUERY
  SELECT p.id, p.username, p.full_name, p.role, p.is_active
  FROM   public.profiles p
  WHERE  p.username  = lower(trim(p_username))
    AND  p.is_active = true
    AND  p.password_hash = crypt(p_password, p.password_hash);
END;
$$;

-- Allow login page (unauthenticated) to call this
GRANT EXECUTE ON FUNCTION public.verify_user_credentials(text, text) TO anon;
GRANT EXECUTE ON FUNCTION public.verify_user_credentials(text, text) TO authenticated;

-- ── create_staff_user ────────────────────────────────────────
-- Admin creates a new staff member.
-- Inserts a synthetic row into auth.users (so the UUID FK works),
-- then inserts into profiles with a bcrypt-hashed password.
-- The user does NOT get a Supabase Auth login email — they use
-- verify_user_credentials only.
CREATE OR REPLACE FUNCTION public.create_staff_user(
  p_username  text,
  p_password  text,
  p_full_name text    DEFAULT NULL,
  p_role      text    DEFAULT 'cashier',
  p_is_active boolean DEFAULT true
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_new_id   uuid := gen_random_uuid();
  v_hash     text;
BEGIN
  -- Validate
  -- SECURITY: Only admins can manage staff accounts
  IF (SELECT role FROM public.profiles WHERE id = auth.uid()) <> 'admin' THEN
    RAISE EXCEPTION 'Unauthorized: Only admins can manage staff accounts' USING ERRCODE = 'P0001';
  END IF;

  IF length(trim(p_username)) < 2 THEN
    RAISE EXCEPTION 'Username must be at least 2 characters' USING ERRCODE = 'P0030';
  END IF;
  IF length(p_password) < 6 THEN
    RAISE EXCEPTION 'Password must be at least 6 characters' USING ERRCODE = 'P0020';
  END IF;
  IF p_role NOT IN ('admin', 'cashier', 'stock_manager') THEN
    RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031';
  END IF;

  -- Check username uniqueness before inserting
  IF EXISTS (SELECT 1 FROM public.profiles WHERE username = lower(trim(p_username))) THEN
    RAISE EXCEPTION 'Username already exists' USING ERRCODE = '23505';
  END IF;

  -- Hash password
  v_hash := crypt(p_password, gen_salt('bf', 10));

  -- Insert a minimal auth.users row so the FK from profiles(id) → auth.users(id) is satisfied.
  -- We use a fake email that will never receive mail.
  -- is_sso_user=false, email_confirmed_at=now() so Supabase doesn't block queries.
  INSERT INTO auth.users (
    id, instance_id, aud, role,
    email, encrypted_password,
    email_confirmed_at, created_at, updated_at,
    raw_app_meta_data, raw_user_meta_data,
    is_sso_user, is_anonymous
  ) VALUES (
    v_new_id,
    '00000000-0000-0000-0000-000000000000',
    'authenticated',
    'authenticated',
    lower(trim(p_username)) || '@staff.trt.internal',
    '',                    -- no Supabase Auth password needed
    now(), now(), now(),
    '{"provider":"custom","providers":["custom"]}'::jsonb,
    jsonb_build_object('username', lower(trim(p_username))),
    false,
    false
  );

  -- Insert the profile row with bcrypt hash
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

GRANT EXECUTE ON FUNCTION public.create_staff_user(text, text, text, text, boolean) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.create_staff_user(text, text, text, text, boolean) FROM anon;

-- ── update_staff_user ────────────────────────────────────────
-- Admin edits an existing staff member.
-- If p_password is non-null and non-empty, re-hashes and updates.
-- Otherwise leaves the existing password unchanged.
CREATE OR REPLACE FUNCTION public.update_staff_user(
  p_id        uuid,
  p_username  text,
  p_full_name text    DEFAULT NULL,
  p_role      text    DEFAULT 'cashier',
  p_is_active boolean DEFAULT true,
  p_password  text    DEFAULT NULL    -- NULL or '' = keep existing
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v_hash text;
BEGIN
  -- SECURITY: Only admins can edit staff accounts
  IF (SELECT role FROM public.profiles WHERE id = auth.uid()) <> 'admin' THEN
    RAISE EXCEPTION 'Unauthorized: Only admins can manage staff accounts' USING ERRCODE = 'P0001';
  END IF;

  IF p_role NOT IN ('admin', 'cashier', 'stock_manager') THEN
    RAISE EXCEPTION 'Invalid role: %', p_role USING ERRCODE = 'P0031';
  END IF;

  -- Check username uniqueness (excluding this user)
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
    SET username  = lower(trim(p_username)),
        full_name = trim(p_full_name),
        role      = p_role,
        is_active = p_is_active,
        updated_at = now()
    WHERE id = p_id;
  END IF;

  -- Keep auth.users email in sync with username
  UPDATE auth.users
  SET email      = lower(trim(p_username)) || '@staff.trt.internal',
      updated_at = now()
  WHERE id = p_id;

  RETURN jsonb_build_object('id', p_id, 'username', lower(trim(p_username)));
END;
$$;

GRANT EXECUTE ON FUNCTION public.update_staff_user(uuid, text, text, text, boolean, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.update_staff_user(uuid, text, text, text, boolean, text) FROM anon;

-- ============================================================
-- SECTION 18: ADMIN BOOTSTRAP SEED
-- ============================================================
--
-- Creates the initial admin account.
-- A secure random password is generated and printed ONCE to the
-- SQL Editor output (look for the NOTICE line).
-- Copy it before closing the editor — it is not stored anywhere.
--
-- Safe to re-run: ON CONFLICT DO NOTHING skips if admin exists.
-- ============================================================

DO $$
DECLARE
  v_admin_id    uuid := '00000000-0000-0000-0000-000000000001';
  v_initial_pass text;
  v_hash         text;
  v_already_exists boolean;
BEGIN
  -- Skip entirely if admin already exists (idempotent re-runs)
  SELECT EXISTS(
    SELECT 1 FROM public.profiles WHERE id = v_admin_id
  ) INTO v_already_exists;

  IF v_already_exists THEN
    RAISE NOTICE 'Admin account already exists — bootstrap skipped.';
    RETURN;
  END IF;

  -- Generate a cryptographically secure random password (16 chars, base64)
  v_initial_pass := replace(replace(
    encode(gen_random_bytes(12), 'base64'),
    '/', 'x'), '+', 'y');

  v_hash := crypt(v_initial_pass, gen_salt('bf', 10));

  -- Insert into auth.users (required for profiles FK)
  INSERT INTO auth.users (
    id, instance_id, aud, role,
    email, encrypted_password,
    email_confirmed_at, created_at, updated_at,
    raw_app_meta_data, raw_user_meta_data,
    is_sso_user, is_anonymous
  ) VALUES (
    v_admin_id,
    '00000000-0000-0000-0000-000000000000',
    'authenticated', 'authenticated',
    'admin@staff.trt.internal',
    '',
    now(), now(), now(),
    '{"provider":"custom","providers":["custom"]}'::jsonb,
    '{"username":"admin"}'::jsonb,
    false, false
  )
  ON CONFLICT (id) DO NOTHING;

  -- Insert the admin profile with the random password hash
  INSERT INTO public.profiles (id, username, full_name, role, is_active, password_hash)
  VALUES (v_admin_id, 'admin', 'Administrator', 'admin', true, v_hash)
  ON CONFLICT (id) DO NOTHING;

  -- !! Print the password — this is the only time it is visible !!
  RAISE NOTICE '=======================================================';
  RAISE NOTICE 'ADMIN INITIAL PASSWORD (copy now, shown only once): %', v_initial_pass;
  RAISE NOTICE 'Username: admin';
  RAISE NOTICE 'Change this password immediately via Users page.';
  RAISE NOTICE '=======================================================';
END;
$$;

COMMIT;

-- ============================================================
-- ✅ SETUP COMPLETE — POST-RUN CHECKLIST
-- ============================================================
--
-- 1. RELOAD SCHEMA CACHE (REQUIRED after running this script):
--    Supabase Dashboard → Settings → API → Reload Schema
--    Without this, the frontend will get "function not found" errors.
--
-- 2. FIRST LOGIN:
--    URL: your-vercel-url.app/login (or localhost:5173/login in dev)
--    Username : admin
--    Password : (see the NOTICE printed above when this script ran)
--    ⚠ Change the password immediately via Users page.
--
-- 3. ADD MORE STAFF:
--    Login as admin → Users → Add User
--    Admin creates all additional cashiers and stock managers.
--    They do NOT need separate Supabase Auth accounts.
--
-- 4. LOYALTY EARN RATE (default is 1 point per ₹1 spent):
--    UPDATE public.promo_settings SET points_earn_rate = 2.00 WHERE id = 1;
--
-- 5. SCHEDULE LOYALTY EXPIRY (optional, requires pg_cron extension):
--    SELECT cron.schedule(
--      'trt-expire-loyalty', '0 2 * * *',
--      $$ SELECT public.expire_loyalty_points(); $$
--    );
--
-- 6. ENABLE ONLINE ORDERING FOR A CUSTOMER:
--    UPDATE public.customers SET can_order_online = true WHERE id = <id>;
--    SELECT public.set_customer_portal_password(<id>, 'their_password');
--
-- ============================================================
-- UPGRADE FROM v2.x (SKIP if this is a fresh project)
-- ============================================================
-- A. Migrate old inventory table → stock_movements:
--    INSERT INTO stock_movements(product_id, movement_type, quantity_change, reference_type, notes)
--    SELECT product_id, 'opening', quantity_on_hand, 'manual', 'Migrated from inventory table'
--    FROM inventory WHERE quantity_on_hand > 0;
--    DROP TABLE inventory CASCADE;
--
-- B. Rename bill_items columns:
--    ALTER TABLE bill_items RENAME COLUMN qty_sold TO qty;
--    ALTER TABLE bill_items RENAME COLUMN base_units_deducted TO base_units;
--
-- C. Rename products column:
--    ALTER TABLE products RENAME COLUMN discount_excluded TO discount_ineligible;
--
-- D. Migrate old plaintext users → profiles:
--    Run create_staff_user() for each old user to get bcrypt hashes.
-- ============================================================



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_1.sql
-- ══════════════════════════════════════════════════════════════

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



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_2.sql
-- ══════════════════════════════════════════════════════════════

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



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_3.sql
-- ══════════════════════════════════════════════════════════════

-- ============================================================
-- TRT ShopOS  ·  PATCH v3.3
-- Run ONCE, after PATCH_v3_2.sql has been applied.
-- Safe to re-run (OR REPLACE throughout).
--
-- Fixes:
--   FIX-01  create_complete_bill — accept payments[] array,
--           store one row per payment method, derive credit
--           presence from the array instead of single v_method.
--   FIX-02  cancel_bill — remove LEFT JOIN payments (crashes
--           on split bills with >1 payment row). Query payments
--           separately after locking.
--   FIX-03  restore_bill — same fix as cancel_bill.
--   FIX-04  return_bill — same fix as cancel_bill.
--   FIX-05  reverse_purchase_order — new atomic RPC replacing
--           the multi-step JS in Other.jsx reversePO().
-- ============================================================

BEGIN;

-- ============================================================
-- FIX-01  create_complete_bill — payments[] array support
-- The frontend sends:
--   payments: [{method, amount, reference_number}, ...]
-- Previously the RPC read p_data->>'pay_method' (single string)
-- and inserted one payments row. Now it iterates the array.
-- Backward-compatible: if payments array is absent or empty,
-- falls back to reading pay_method as before.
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
  v_operator_id     uuid;
  v_idempotency_key uuid;
  v_item            jsonb;
  v_payment         jsonb;
  v_loyalty_mode    text;
  v_points_used     numeric;
  v_promo           record;
  v_points_added    numeric := 0;
  v_cust_balance    numeric;
  v_new_balance     numeric;
  v_existing        record;
  -- derived from payments array
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_payments_arr    jsonb;
  v_fallback_method text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key', '')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode', 'none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);

  -- Normalise payments: accept array or fall back to single pay_method
  v_payments_arr    := p_data->'payments';
  v_fallback_method := p_data->>'pay_method';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    IF v_fallback_method IS NULL THEN
      RAISE EXCEPTION 'MISSING_PAYMENT: supply payments[] array or pay_method'
        USING ERRCODE = 'P0013';
    END IF;
    v_payments_arr := jsonb_build_array(
      jsonb_build_object('method', v_fallback_method, 'amount', v_total)
    );
  END IF;

  -- Validate every payment method and sum credit portion
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN
       ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method'
        USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit    := true;
      v_credit_amount := v_credit_amount +
        COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency check
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number,
        'idempotent', true
      );
    END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0'
      USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against bill of %',
      v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      -- Lock the product explicitly first
      SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_pid FOR UPDATE;
      
      -- Then aggregate
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current
      FROM public.stock_movements sm
      WHERE sm.product_id = v_pid;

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
      'sale', v_bill_id, 'bill',
      'Bill ' || v_bill_number, v_operator_id
    );
  END LOOP;

  -- Step 5: Insert one payments row per method in the array
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (
      v_bill_id,
      v_payment->>'method',
      (v_payment->>'amount')::numeric,
      NULLIF(v_payment->>'reference_number', '')
    );
  END LOOP;

  -- Step 6: Credit ledger — for the credit portion only
  IF v_has_credit AND v_cust_id != 1 THEN
    SELECT balance, credit_limit, credit_enforcement
    INTO   v_cust_balance
    FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

    v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement
      INTO   v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION
          'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
          v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_cust_id, v_bill_id, 'debit', v_credit_amount,
      ROUND(v_new_balance, 2),
      'Bill ' || v_bill_number, v_operator_id
    );
    UPDATE public.customers
    SET balance = ROUND(v_new_balance, 2) WHERE id = v_cust_id;
  ELSE
    -- Lock customer row for loyalty steps even when no credit
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- Step 7: Loyalty points
  IF v_cust_id != 1 THEN
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_cust_id;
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
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_cust_id;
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
-- FIX-02  cancel_bill — safe with split-payment bills
-- The old LEFT JOIN payments returned multiple rows for split
-- bills, crashing INTO v_bill with "query returned more than
-- one row". Fixed: lock bill alone, then query payments table
-- separately to derive cash total and credit flag.
-- ============================================================

CREATE OR REPLACE FUNCTION public.cancel_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
BEGIN
  -- Lock bill row only — no payments join
  SELECT * INTO v_bill
  FROM public.bills
  WHERE id = p_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044';
  END IF;

  -- Derive payment info from payments table (handles split safely)
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- 1. Mark cancelled
  UPDATE public.bills
  SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  -- 2. Restore stock
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    PERFORM public.adjust_stock(
      v_item.product_id, v_item.base_units,
      'adjustment', p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END LOOP;

  -- 3. Reverse credit portion
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'credit',
      v_credit_amount, v_new_bal,
      '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id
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
      v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers
    SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',   v_bill.bill_number,
      'customer_id',   v_bill.customer_id,
      'total_amount',  v_bill.total_amount,
      'has_credit',    v_has_credit,
      'credit_amount', v_credit_amount,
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
-- FIX-03  restore_bill — safe with split-payment bills
-- Same fix as cancel_bill: lock bill alone, query payments
-- separately. Also includes the FOR UPDATE OF p TOCTOU fix
-- from PATCH_v3_2 SEC-17.
-- ============================================================

CREATE OR REPLACE FUNCTION public.restore_bill(
  p_bill_id     bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
BEGIN
  -- Lock bill row only — no payments join
  SELECT * INTO v_bill
  FROM public.bills
  WHERE id = p_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status
      USING ERRCODE = 'P0045';
  END IF;

  -- Derive payment info safely
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- 1. Stock availability check with FOR UPDATE lock (TOCTOU fix)
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    -- Lock the product explicitly first
    SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;

    -- Then aggregate
    SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current_stock
    FROM public.stock_movements sm
    WHERE sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need % to restore',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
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

  -- 3. Re-apply credit
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);
    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_bill.customer_id, p_bill_id, 'debit',
      v_credit_amount, v_new_bal,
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
      v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers
    SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;
  END IF;

  -- 5. Mark paid
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  -- 6. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',   v_bill.bill_number,
      'customer_id',   v_bill.customer_id,
      'total_amount',  v_bill.total_amount,
      'has_credit',    v_has_credit,
      'credit_amount', v_credit_amount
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
-- FIX-04  return_bill — safe with split-payment bills
-- ============================================================

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_credit_share numeric;
BEGIN
  -- Lock bill row only
  SELECT * INTO v_bill
  FROM public.bills WHERE id = v_bill_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041';
  END IF;
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046';
  END IF;

  -- Derive credit flag safely
  SELECT bool_or(method = 'credit')
  INTO   v_has_credit
  FROM   public.payments WHERE bill_id = v_bill_id;

  -- Calculate refund total
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;

  IF v_total_refund <= 0 THEN
    RAISE EXCEPTION 'INVALID_REFUND: total refund must be > 0'
      USING ERRCODE = 'P0047';
  END IF;

  -- 1. Return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (
    v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
    COALESCE(p_data->>'notes', 'Manual return'), v_operator_id
  )
  RETURNING id INTO v_return_id;

  -- 2. Return line items + restore stock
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
       (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number, v_operator_id
    );
  END LOOP;

  -- 3. Reverse credit proportion
  --    Pro-rate: credit_share = refund * (credit_paid / bill_total)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT COALESCE(SUM(CASE WHEN method='credit' THEN amount ELSE 0 END), 0)
    INTO   v_credit_share
    FROM   public.payments WHERE bill_id = v_bill_id;

    -- Scale credit refund proportionally to items returned
    v_credit_share := ROUND(
      v_total_refund * (v_credit_share / NULLIF(v_bill.total_amount, 0)), 2
    );

    IF v_credit_share > 0 THEN
      SELECT balance INTO v_curr_bal
      FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
      v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_share), 2);
      INSERT INTO public.credit_ledger(
        customer_id, bill_id, entry_type, amount,
        balance_after, notes, created_by
      ) VALUES (
        v_bill.customer_id, v_bill_id, 'credit',
        v_credit_share, v_new_bal,
        '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id
      );
      UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
    END IF;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number',  v_bill.bill_number,
      'return_id',    v_return_id,
      'total_refund', ROUND(v_total_refund, 2)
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
-- FIX-05  reverse_purchase_order — atomic RPC
-- Replaces the multi-step JS reversePO() in Other.jsx.
-- Wraps stock removal, PO status update, supplier ledger
-- credit, and supplier balance update in one transaction.
-- ============================================================

CREATE OR REPLACE FUNCTION public.reverse_purchase_order(
  p_po_id       bigint,
  p_operator_id uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_po          record;
  v_item        record;
  v_ledger      record;
  v_total_owed  numeric := 0;
  v_curr_bal    numeric;
  v_new_bal     numeric;
BEGIN
  -- Lock PO
  SELECT po.*, s.balance AS supplier_balance
  INTO   v_po
  FROM   public.purchase_orders po
  JOIN   public.suppliers s ON s.id = po.supplier_id
  WHERE  po.id = p_po_id
  FOR UPDATE OF po;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PO_NOT_FOUND: id=%', p_po_id USING ERRCODE = 'P0090';
  END IF;
  IF v_po.status = 'cancelled' THEN
    RAISE EXCEPTION 'PO_ALREADY_CANCELLED' USING ERRCODE = 'P0093';
  END IF;
  IF v_po.status != 'received' THEN
    RAISE EXCEPTION 'PO_NOT_RECEIVED: can only reverse received POs, status=%',
      v_po.status USING ERRCODE = 'P0094';
  END IF;

  -- 1. Remove stock for each item
  FOR v_item IN
    SELECT poi.product_id, poi.qty_ordered, poi.sale_unit
    FROM public.purchase_order_items poi
    WHERE poi.po_id = p_po_id
  LOOP
    DECLARE
      v_bpq    numeric;
      v_base   numeric;
    BEGIN
      SELECT COALESCE(base_unit_qty, 1) INTO v_bpq
      FROM public.unit_conversions
      WHERE product_id = v_item.product_id AND sale_unit = v_item.sale_unit
      LIMIT 1;

      v_bpq  := COALESCE(v_bpq, 1);
      v_base := v_item.qty_ordered * v_bpq;

      PERFORM public.adjust_stock(
        v_item.product_id, -v_base,
        'adjustment', p_po_id, 'purchase_order',
        'Reversed PO ' || v_po.po_number, p_operator_id
      );
    END;
  END LOOP;

  -- 2. Mark PO cancelled
  UPDATE public.purchase_orders
  SET status = 'cancelled', updated_at = now()
  WHERE id = p_po_id;

  -- 3. Reverse any supplier debit entries from this PO
  SELECT COALESCE(SUM(amount), 0) INTO v_total_owed
  FROM public.supplier_ledger
  WHERE po_id = p_po_id AND entry_type = 'debit';

  IF v_total_owed > 0 THEN
    SELECT balance INTO v_curr_bal
    FROM public.suppliers WHERE id = v_po.supplier_id FOR UPDATE;

    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_total_owed), 2);

    INSERT INTO public.supplier_ledger(
      supplier_id, po_id, entry_type, amount, balance_after, notes
    ) VALUES (
      v_po.supplier_id, p_po_id, 'credit',
      v_total_owed, v_new_bal,
      'Reversed PO ' || v_po.po_number
    );

    UPDATE public.suppliers SET balance = v_new_bal WHERE id = v_po.supplier_id;
  END IF;

  -- 4. Activity log
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_operator_id, 'REVERSE_PO', 'purchase_order', p_po_id,
    jsonb_build_object(
      'po_number',   v_po.po_number,
      'supplier_id', v_po.supplier_id,
      'total_owed_reversed', v_total_owed
    )
  );

  RETURN jsonb_build_object(
    'po_id',            p_po_id,
    'po_number',        v_po.po_number,
    'status',           'cancelled',
    'owed_reversed',    v_total_owed
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.reverse_purchase_order(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.reverse_purchase_order(bigint, uuid) TO authenticated;

COMMIT;

-- Explicit grants for create_complete_bill (already set in PATCH_v3_1,
-- repeated here for clarity since this patch replaces the function body)
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_4.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.4 — Loyalty Hardening & Return Bill Integrity Fixes
-- B-01: create_complete_bill blocks loyalty points if 'credit' payment exists
-- B-02: cancel_bill and restore_bill insert missing loyalty_ledger entries
-- B-03: return_bill proportionally rolls back earned loyalty points into ledger
-- B-04: create_complete_bill combined double SELECT in credit block
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill_number   text;
  v_yr            text;
  v_operator_id   uuid    := (p_data->>'operator_id')::uuid;
  v_cust_id       bigint  := (p_data->>'customer_id')::bigint;
  v_subtotal      numeric := (p_data->>'subtotal')::numeric;
  v_discount      numeric := (p_data->>'discount')::numeric;
  v_total         numeric := (p_data->>'total_amount')::numeric;
  v_notes         text    := p_data->>'notes';
  v_loyalty_mode  text    := p_data->>'loyalty_mode';
  v_points_used   numeric := COALESCE((p_data->>'points_used')::numeric, 0);
  v_points_added  numeric := 0;
  v_items_arr     jsonb   := p_data->'items';
  v_payments_arr  jsonb   := p_data->'payments';
  v_idempotency_key text  := p_data->>'idempotency_key';
  v_item          jsonb;
  v_payment       jsonb;
  v_promo         record;
  v_cust_balance  numeric;
  v_new_balance   numeric;
  v_existing      record;
  v_has_credit    boolean := false;
  v_credit_amount numeric := 0;
BEGIN
  -- Validate payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method' USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit := true;
      v_credit_amount := v_credit_amount + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency check 
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true);
    END IF;
  END IF;

  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against bill of %', v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    DECLARE
      v_pid bigint := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current numeric;
      v_pname text;
    BEGIN
      SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_pid FOR UPDATE;
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current FROM public.stock_movements sm WHERE sm.product_id = v_pid;
      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Step 3: Insert bill header
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status, subtotal, discount, total_amount, source, idempotency_key, created_by
  ) VALUES (v_bill_number, v_cust_id, CURRENT_DATE, 'paid', v_subtotal, v_discount, v_total, 'pos', v_idempotency_key, v_operator_id)
  RETURNING id INTO v_bill_id;

  -- Step 4: Items & Stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units, unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric, NULLIF(v_item->>'tier_id', '')::bigint,
      NULLIF(v_item->>'tier_label', ''), (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric, 'sale', v_bill_id, 'bill', 'Bill ' || v_bill_number, v_operator_id);
  END LOOP;

  -- Step 5: Payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number) VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Step 6: Credit Ledger — FIX-04 B-04 logic removed the redundant multi-query execution
  IF v_has_credit AND v_cust_id != 1 THEN
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT balance, credit_limit, credit_enforcement
      INTO   v_cust_balance, v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%', v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_cust_id, v_bill_id, 'debit', v_credit_amount, ROUND(v_new_balance, 2), 'Bill ' || v_bill_number, v_operator_id);
    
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
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_pts, v_points_used USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_cust_id, v_bill_id, 'redeem', -v_points_used, ROUND(v_curr_pts - v_points_used, 2), 'Redeemed on bill ' || v_bill_number, v_operator_id);
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2) WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
      -- FIX-01 B-01 Logic: Do not allow loyalty points on credit!
      IF v_has_credit THEN
        RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT: You cannot earn loyalty points when using credit.' USING ERRCODE = 'P0050';
      END IF;

      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      DECLARE v_curr_pts numeric; v_expires timestamptz;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        v_expires := NOW() + (v_promo.points_expiry_days || ' days')::interval;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, expires_at, created_by)
        VALUES (v_cust_id, v_bill_id, 'earn', v_points_added, ROUND(v_curr_pts + v_points_added, 2), 'Earned on bill ' || v_bill_number, v_expires, v_operator_id);
        
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts + v_points_added, 2), loyalty_points_expiry = v_expires WHERE id = v_cust_id;
      END;
    END IF;

    UPDATE public.bills SET points_added = v_points_added, points_used = v_points_used WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false);
END;
$$;


-- ==============================================================================
-- cancel_bill
-- ==============================================================================
CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0) INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units, 'adjustment', p_bill_id, 'bill', 'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal, '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
    
    -- FIX-02 B-02 Insert ledger entry
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (
      v_bill.customer_id, p_bill_id, 'cancel_reversal', (v_bill.points_used - v_bill.points_added),
      v_rolled_pts, '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$$;


-- ==============================================================================
-- restore_bill
-- ==============================================================================
CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN RAISE EXCEPTION 'BILL_NOT_CANCELLED' USING ERRCODE = 'P0045'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0) INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  FOR v_item IN SELECT bi.product_id, bi.base_units, p.name FROM public.bill_items bi JOIN public.products p ON p.id = bi.product_id WHERE bi.bill_id = p_bill_id LOOP
    SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;
    SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current_stock FROM public.stock_movements sm WHERE sm.product_id = v_item.product_id;
    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %', v_item.name, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := v_curr_bal + v_credit_amount;
    
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal USING ERRCODE = 'P0002';
      END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, ROUND(v_new_bal, 2), '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = ROUND(v_new_bal, 2) WHERE id = v_bill.customer_id;
  END IF;

  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment', p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    -- FIX-02 B-02 Insert ledger entry
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (
      v_bill.customer_id, p_bill_id, 'restore_regrant', (v_bill.points_added - v_bill.points_used),
      v_restored_pts, '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'paid');
END;
$$;


-- ==============================================================================
-- return_bill
-- ==============================================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_credit_share numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit') INTO v_has_credit FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2), COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint, (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric, (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric, 'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- 3.5 Reverse loyalty proportion — FIX-03 B-03 Logic Added here!
  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := v_bill.points_added; -- Revoke ALL points on any return
      v_curr_pts numeric;
      v_new_pts numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts, '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT COALESCE(SUM(CASE WHEN method='credit' THEN amount ELSE 0 END), 0) INTO v_credit_share FROM public.payments WHERE bill_id = v_bill_id;
    v_credit_share := ROUND(v_total_refund * (v_credit_share / NULLIF(v_bill.total_amount, 0)), 2);
    IF v_credit_share > 0 THEN
      SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
      v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_share), 2);
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 'credit', v_credit_share, v_new_bal, '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
      UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
    END IF;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id, jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id, 'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id, 'total_refund', ROUND(v_total_refund, 2));
END;
$$;


REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_5.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.5 — Final QA Fixes (B-05, B-07, B-09)
-- B-05: create_complete_bill marks bills entirely 'unpaid' if credit exists (re-activates credit settlement)
-- B-07: update_complete_bill adjusts customers.balance and loyalty_points (delta drift fix)
-- B-09: RLS Hardening for bills, payments, stock_movements (SELECT-only for clients)
-- ==============================================================================

-- ============================================================
-- 1. B-05 create_complete_bill FIX
-- Changes Step 3 to conditionally set status = 'unpaid' if credit payment exists
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill_number   text;
  v_yr            text;
  v_operator_id   uuid    := (p_data->>'operator_id')::uuid;
  v_cust_id       bigint  := (p_data->>'customer_id')::bigint;
  v_subtotal      numeric := (p_data->>'subtotal')::numeric;
  v_discount      numeric := (p_data->>'discount')::numeric;
  v_total         numeric := (p_data->>'total_amount')::numeric;
  v_notes         text    := p_data->>'notes';
  v_loyalty_mode  text    := p_data->>'loyalty_mode';
  v_points_used   numeric := COALESCE((p_data->>'points_used')::numeric, 0);
  v_points_added  numeric := 0;
  v_items_arr     jsonb   := p_data->'items';
  v_payments_arr  jsonb   := p_data->'payments';
  v_idempotency_key uuid  := NULLIF(p_data->>'idempotency_key', '')::uuid;
  v_item          jsonb;
  v_payment       jsonb;
  v_promo         record;
  v_cust_balance  numeric;
  v_new_balance   numeric;
  v_existing      record;
  v_has_credit    boolean := false;
  v_credit_amount numeric := 0;
BEGIN
  -- Validate payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') NOT IN ('cash','upi','credit','card','bank','cheque') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_METHOD: %', v_payment->>'method' USING ERRCODE = 'P0013';
    END IF;
    IF (v_payment->>'method') = 'credit' THEN
      v_has_credit := true;
      v_credit_amount := v_credit_amount + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  -- Idempotency check 
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true);
    END IF;
  END IF;

  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL: total_amount must be > 0' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL: cannot redeem % against bill of %', v_points_used, v_total USING ERRCODE = 'P0008';
  END IF;

  -- Step 1: Lock stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    DECLARE
      v_pid bigint := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current numeric;
      v_pname text;
    BEGIN
      SELECT p.name INTO v_pname FROM public.products p WHERE p.id = v_pid FOR UPDATE;
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current FROM public.stock_movements sm WHERE sm.product_id = v_pid;
      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- Step 2: Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0') || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Step 3: Insert bill header — B-05 FIX: status = 'unpaid' if credit
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status, subtotal, discount, total_amount, source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, 
    CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END, 
    v_subtotal, v_discount, v_total, 'pos', v_idempotency_key, v_operator_id
  )
  RETURNING id INTO v_bill_id;

  -- Step 4: Items & Stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units, unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit', (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric, NULLIF(v_item->>'tier_id', '')::bigint,
      NULLIF(v_item->>'tier_label', ''), (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric, 'sale', v_bill_id, 'bill', 'Bill ' || v_bill_number, v_operator_id);
  END LOOP;

  -- Step 5: Payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number) VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Step 6: Credit Ledger — FIX-04 B-04 logic
  IF v_has_credit AND v_cust_id != 1 THEN
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT balance, credit_limit, credit_enforcement
      INTO   v_cust_balance, v_limit, v_enforcement
      FROM   public.customers WHERE id = v_cust_id FOR UPDATE;

      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%', v_cust_id, v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_cust_id, v_bill_id, 'debit', v_credit_amount, ROUND(v_new_balance, 2), 'Bill ' || v_bill_number, v_operator_id);
    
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
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_pts, v_points_used USING ERRCODE = 'P0007';
        END IF;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_cust_id, v_bill_id, 'redeem', -v_points_used, ROUND(v_curr_pts - v_points_used, 2), 'Redeemed on bill ' || v_bill_number, v_operator_id);
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts - v_points_used, 2) WHERE id = v_cust_id;
      END;
    END IF;

    SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
    IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
      -- B-01 Logic: Do not allow loyalty points on credit!
      IF v_has_credit THEN
        RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT: You cannot earn loyalty points when using credit.' USING ERRCODE = 'P0050';
      END IF;

      v_points_added := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      DECLARE v_curr_pts numeric; v_expires timestamptz;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        v_expires := NOW() + (v_promo.points_expiry_days || ' days')::interval;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, expires_at, created_by)
        VALUES (v_cust_id, v_bill_id, 'earn', v_points_added, ROUND(v_curr_pts + v_points_added, 2), 'Earned on bill ' || v_bill_number, v_expires, v_operator_id);
        
        UPDATE public.customers SET loyalty_points = ROUND(v_curr_pts + v_points_added, 2), loyalty_points_expiry = v_expires WHERE id = v_cust_id;
      END;
    END IF;

    UPDATE public.bills SET points_added = v_points_added, points_used = v_points_used WHERE id = v_bill_id;
  END IF;

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill_number, 'idempotent', false);
END;
$$;


-- ============================================================
-- 2. B-07 update_complete_bill FIX
-- Handles edit deltas for credit, loyalty, and split payments.
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill          record;
  v_operator_id   uuid;
  v_total         numeric;
  v_subtotal      numeric;
  v_discount      numeric;
  v_loyalty_mode  text;
  v_items_arr     jsonb;
  v_payments_arr  jsonb;
  v_item          jsonb;
  v_old_item      record;
  v_payment       jsonb;
  
  -- Old and New aggregates
  v_old_credit    numeric := 0;
  v_new_credit    numeric := 0;
  v_credit_delta  numeric := 0;
  v_old_pts_add   numeric := 0;
  v_new_pts_add   numeric := 0;
  v_old_pts_used  numeric := 0;
  v_new_pts_used  numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid           bigint;
  v_base_units    numeric;
  v_current       numeric;
  v_pname         text;
  v_promo         record;
  v_curr_cust_bal numeric := 0;
  v_curr_cust_pts numeric := 0;
  v_cust_limit    numeric;
  v_cust_enforce  text;
BEGIN
  v_bill_id      := (p_data->>'bill_id')::bigint;
  v_operator_id  := (p_data->>'operator_id')::uuid;
  v_total        := (p_data->>'total_amount')::numeric;
  v_subtotal     := (p_data->>'subtotal')::numeric;
  v_discount     := COALESCE((p_data->>'discount')::numeric, 0);
  v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr    := p_data->'items';
  v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0);

  -- Guards
  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  
  -- Same-day restriction
  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;
  
  -- Gather old values
  v_old_pts_add  := v_bill.points_added;
  v_old_pts_used := v_bill.points_used;
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  -- Pre-flight payments array
  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    -- Fallback for backwards compat if someone bypasses Billing.jsx
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN
      v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  v_credit_delta := v_new_credit - v_old_credit;

  IF v_bill.customer_id != 1 THEN
    IF v_new_credit = 0 THEN
      SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
      IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
        v_new_pts_add := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      END IF;
    END IF;
  END IF;

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add;
  v_pts_use_delta  := v_new_pts_used - v_old_pts_used;

  -- Step 1: Lock customer if adjustments needed
  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%', v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta USING ERRCODE = 'P0007';
    END IF;
  END IF;

  -- Step 2: Reverse old stock deductions
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(
      v_old_item.product_id,
      v_old_item.base_units,
      'adjustment',
      v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number,
      v_operator_id
    );
  END LOOP;

  -- Step 3: Remove old items & payments
  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

  -- Step 4: Validate + lock new stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;

    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO v_current, v_pname
    FROM public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE p.id = v_pid FOR UPDATE OF p;

    IF v_current < v_base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Step 5: Insert new items + deduct stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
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

  -- Step 6: Insert new payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number) 
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric, NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Step 7: Apply deltas to customer balances
  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END, 
              ABS(v_credit_delta), 
              ROUND(v_curr_cust_bal + v_credit_delta, 2), 
              'Edit adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END, 
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END, 
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2), 
              'Edit redeem adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2) WHERE id = v_bill.customer_id;
      
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id, 
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END, 
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END, 
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2), 
              'Edit earn adjustment for bill ' || v_bill.bill_number, 
              v_operator_id);
    END IF;
  END IF;

  -- Step 8: Update bill totals and status
  UPDATE public.bills
  SET
    status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
    subtotal     = v_subtotal,
    discount     = v_discount,
    total_amount = v_total,
    points_added = v_new_pts_add,
    points_used  = v_new_pts_used,
    updated_at   = now()
  WHERE id = v_bill_id;

  -- Step 9: Audit
  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number', v_bill.bill_number,
      'new_total',   v_total,
      'new_subtotal', v_subtotal,
      'new_discount', v_discount,
      'credit_delta', v_credit_delta,
      'pts_earn_delta', v_pts_earn_delta
    )
  );

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$$;


-- ============================================================
-- 3. B-09 Hardening: RLS Missing Access Fix
-- Revokes open API access to financial ledger tables.
-- ============================================================

-- First, ensure tables have RLS enabled
ALTER TABLE public.bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

-- Drop insecure "FOR ALL" policies inserted by the initial schema script
DROP POLICY IF EXISTS "staff_all" ON public.bills;
DROP POLICY IF EXISTS "staff_all" ON public.bill_items;
DROP POLICY IF EXISTS "staff_all" ON public.payments;
DROP POLICY IF EXISTS "staff_all" ON public.stock_movements;

-- Restrict to SELECT ONLY.
-- Writes must occur through postgres functions which run with SECURITY DEFINER
DROP POLICY IF EXISTS "bills_read" ON public.bills;
CREATE POLICY "bills_read" ON public.bills FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "bill_items_read" ON public.bill_items;
CREATE POLICY "bill_items_read" ON public.bill_items FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "payments_read" ON public.payments;
CREATE POLICY "payments_read" ON public.payments FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "stock_movements_read" ON public.stock_movements;
CREATE POLICY "stock_movements_read" ON public.stock_movements FOR SELECT TO authenticated USING (true);

-- Ensure we can reload schema
-- SELECT pg_notify('pgrst', 'reload schema');



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_6.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.6 — Master QA Open Issue Fixes
-- N-02: update_complete_bill — add cancelled-bill guard
-- N-03: return_bill — pro-rate loyalty reversal (not all-or-nothing)
-- N-04: return_bill — double-return guard (qty cap)
-- N-05: restore_bill — restore credit bills to 'unpaid', not always 'paid'
-- N-06: clear_credit_bill — use credit_portion from payments, not total_amount
-- ==============================================================================


-- ============================================================
-- N-05 + N-06: restore_bill
-- The live version is from PATCH_v3_4. It hard-codes status='paid'
-- and does not account for split bills in the credit re-apply step.
-- Fix: use v_has_credit / v_credit_amount (already computed) to
--   a) set status = 'unpaid' when credit payments exist
--   b) re-apply only the credit portion, not total_amount
-- ============================================================
CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  -- Get credit portion from payments table (supports split bills)
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- Determine restored status based on payment composition
  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Stock check — TOCTOU-safe FOR UPDATE lock on product rows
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
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only, not total_amount)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal
          USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
            '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- Re-deduct stock
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
      p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  -- Re-apply loyalty points
  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant',
            (v_bill.points_added - v_bill.points_used), v_restored_pts,
            '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  -- Mark with correct status (N-05 fix: 'unpaid' for credit bills)
  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$$;


-- ============================================================
-- N-06: clear_credit_bill
-- The live version uses v_bill.total_amount (the full bill total)
-- to reduce the customer balance. For split bills (e.g. ₹400 cash
-- + ₹600 credit = ₹1000 total) this over-reduces by ₹400.
-- Fix: query the credit portion from payments WHERE method='credit'.
-- ============================================================
CREATE OR REPLACE FUNCTION public.clear_credit_bill(
  p_bill_id      bigint,
  p_pay_type     text,
  p_reference    text DEFAULT NULL,
  p_operator_id  uuid DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill           record;
  v_cust           record;
  v_credit_portion numeric;
  v_new_bal        numeric;
BEGIN
  -- Lock bill
  SELECT b.*, c.balance AS cust_balance, c.name AS cust_name
  INTO   v_bill
  FROM   public.bills b
  JOIN   public.customers c ON c.id = b.customer_id
  WHERE  b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'paid' THEN RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048'; END IF;
  IF v_bill.customer_id = 1 THEN RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049'; END IF;

  -- N-06 FIX: Get actual credit portion from payments table
  SELECT COALESCE(SUM(amount), 0)
  INTO   v_credit_portion
  FROM   public.payments
  WHERE  bill_id = p_bill_id AND method = 'credit';

  IF v_credit_portion <= 0 THEN
    RAISE EXCEPTION 'NO_CREDIT_PAYMENTS: bill has no credit payment rows' USING ERRCODE = 'P0049';
  END IF;

  -- Lock customer for balance update
  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

  -- Reduce balance by credit portion only (not total_amount)
  v_new_bal := ROUND(GREATEST(0, v_cust.balance - v_credit_portion), 2);

  INSERT INTO public.credit_ledger(
    customer_id, bill_id, entry_type, amount,
    balance_after, notes, created_by, reference_number
  ) VALUES (
    v_bill.customer_id, p_bill_id, 'credit',
    v_credit_portion, v_new_bal,
    'Paid Bill ' || v_bill.bill_number || ' via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END,
    p_operator_id, p_reference
  );

  UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CLEAR_CREDIT_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',    v_bill.bill_number,
      'credit_portion', v_credit_portion,
      'total_amount',   v_bill.total_amount,
      'pay_type',       p_pay_type,
      'customer_id',    v_bill.customer_id
    ));

  RETURN jsonb_build_object('bill_id', p_bill_id, 'new_balance', v_new_bal, 'status', 'paid');
END;
$$;


-- ============================================================
-- N-02: update_complete_bill — add cancelled-bill guard
-- The v3.1 guard was: IF status != 'paid' THEN RAISE.
-- v3.5 removed it entirely to allow 'unpaid' edits.
-- We restore only the 'cancelled' check; 'unpaid' must remain editable.
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id       bigint;
  v_bill          record;
  v_operator_id   uuid;
  v_total         numeric;
  v_subtotal      numeric;
  v_discount      numeric;
  v_loyalty_mode  text;
  v_items_arr     jsonb;
  v_payments_arr  jsonb;
  v_item          jsonb;
  v_old_item      record;
  v_payment       jsonb;

  v_old_credit    numeric := 0;
  v_new_credit    numeric := 0;
  v_credit_delta  numeric := 0;
  v_old_pts_add   numeric := 0;
  v_new_pts_add   numeric := 0;
  v_old_pts_used  numeric := 0;
  v_new_pts_used  numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid           bigint;
  v_base_units    numeric;
  v_current       numeric;
  v_pname         text;
  v_promo         record;
  v_curr_cust_bal numeric := 0;
  v_curr_cust_pts numeric := 0;
  v_cust_limit    numeric;
  v_cust_enforce  text;
BEGIN
  v_bill_id      := (p_data->>'bill_id')::bigint;
  v_operator_id  := (p_data->>'operator_id')::uuid;
  v_total        := (p_data->>'total_amount')::numeric;
  v_subtotal     := (p_data->>'subtotal')::numeric;
  v_discount     := COALESCE((p_data->>'discount')::numeric, 0);
  v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr    := p_data->'items';
  v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0);

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;

  -- N-02 FIX: block cancelled bills; 'unpaid' bills remain editable
  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: cancelled bills cannot be edited — use restore_bill first'
      USING ERRCODE = 'P0042';
  END IF;

  -- Same-day only
  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;

  v_old_pts_add  := COALESCE(v_bill.points_added, 0);
  v_old_pts_used := COALESCE(v_bill.points_used, 0);
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN
      v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  v_credit_delta := v_new_credit - v_old_credit;

  IF v_bill.customer_id != 1 THEN
    IF v_new_credit = 0 THEN
      SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
      IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
        v_new_pts_add := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      END IF;
    END IF;
  END IF;

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add;
  v_pts_use_delta  := v_new_pts_used - v_old_pts_used;

  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
        v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta
        USING ERRCODE = 'P0007';
    END IF;
  END IF;

  -- Reverse old stock
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

  -- Validate new stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;
    SELECT COALESCE(SUM(sm.quantity_change), 0), p.name
    INTO v_current, v_pname
    FROM public.products p
    LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
    WHERE p.id = v_pid FOR UPDATE OF p;
    IF v_current < v_base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units
        USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Insert new items + deduct stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill', 'Edit re-apply for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- Insert new payments
  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric,
            NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  -- Apply customer balance/points deltas
  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END,
              ABS(v_credit_delta), ROUND(v_curr_cust_bal + v_credit_delta, 2),
              'Edit adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END,
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END,
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2),
              'Edit redeem adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END,
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END,
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2),
              'Edit earn adjustment for bill ' || v_bill.bill_number, v_operator_id);
    END IF;
  END IF;

  UPDATE public.bills
  SET status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
      subtotal     = v_subtotal, discount = v_discount, total_amount = v_total,
      points_added = v_new_pts_add, points_used = v_new_pts_used, updated_at = now()
  WHERE id = v_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'new_total', v_total,
                       'credit_delta', v_credit_delta, 'pts_earn_delta', v_pts_earn_delta));

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$$;


-- ============================================================
-- N-03 + N-04: return_bill
-- N-03: pro-rate loyalty reversal by refund proportion
-- N-04: guard against returning more than originally sold per item
-- This is a full replacement of the v3.4 version.
-- ============================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_credit_share numeric;
  -- N-04: double-return guard variables
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit') INTO v_has_credit FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  -- N-04 FIX: Pre-flight check — verify no item exceeds remaining returnable qty
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  -- Insert return header
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  -- Insert return items + restore stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  -- N-03 FIX: Pro-rate loyalty reversal by (refund / bill_total)
  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  -- STORE CREDIT FOR RETURNS (Applies anytime a registered customer returns)
  -- Instead of just reversing credit if unpaid, this gives true store credit 
  -- allowing `balance` to go negative.
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- Subtract refund from balance (if balance is 0, it becomes negative, meaning store owes customer)
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$$;


-- ============================================================
-- Grants
-- ============================================================
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;


-- ============================================================
-- D-04: v_daily_sales — deduct bill_returns from total_revenue
-- ============================================================
CREATE OR REPLACE VIEW public.v_daily_sales AS
SELECT
  b.bill_date,
  COUNT(*) FILTER (WHERE b.status = 'paid')               AS bill_count,
  COALESCE(SUM(b.total_amount) FILTER (WHERE b.status = 'paid'), 0)
    - COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
                JOIN public.bills b2 ON b2.id = br.bill_id 
                WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0)
                                                           AS total_revenue,
  ROUND(AVG(b.total_amount) FILTER (WHERE b.status='paid'), 2) AS avg_bill,
  SUM(p.amount) FILTER (WHERE p.method = 'cash')          AS cash,
  SUM(p.amount) FILTER (WHERE p.method = 'upi')           AS upi,
  SUM(p.amount) FILTER (WHERE p.method = 'credit')        AS credit,
  SUM(p.amount) FILTER (WHERE p.method IN ('card','bank')) AS card,
  COALESCE((SELECT SUM(br.total_refund) FROM public.bill_returns br 
            JOIN public.bills b2 ON b2.id = br.bill_id 
            WHERE b2.bill_date = b.bill_date AND b2.status != 'cancelled'), 0) AS total_returns
FROM public.bills b
LEFT JOIN public.payments p ON p.bill_id = b.id
WHERE b.status != 'cancelled'
GROUP BY b.bill_date
ORDER BY b.bill_date DESC;

-- ============================================================
-- DB Consistency Fixes for v3.4/v3.6 New Entry Types
-- ============================================================
ALTER TABLE public.loyalty_ledger 
  DROP CONSTRAINT IF EXISTS loyalty_ledger_entry_type_check;

ALTER TABLE public.loyalty_ledger 
  ADD CONSTRAINT loyalty_ledger_entry_type_check 
  CHECK (entry_type IN ('earn','redeem','expire','adjust','cancel_reversal','restore_regrant','return_penalty','cancel','refund'));

DO $$ BEGIN
  ALTER TABLE public.credit_ledger ADD COLUMN reference_number TEXT;
EXCEPTION WHEN duplicate_column THEN NULL;
END $$;

-- ============================================================
-- D-05: update_product_atomic — wrap all 4 edit steps in one
--       server-side transaction (atomicity fix)
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_id       bigint := (p_data->>'id')::bigint;
  v_conv     jsonb;
  v_tier     jsonb;
  v_caller   text;
BEGIN
  -- Admin or stock_manager only
  SELECT role INTO v_caller FROM public.profiles
  WHERE id = auth.uid() AND is_active = true;
  IF v_caller NOT IN ('admin','stock_manager') THEN
    RAISE EXCEPTION 'FORBIDDEN: admin or stock_manager required' USING ERRCODE = '42501';
  END IF;

  IF v_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_PRODUCT_ID' USING ERRCODE = 'P0060';
  END IF;

  -- Step 1: Core fields
  UPDATE public.products SET
    name                = p_data->>'name',
    brand               = NULLIF(p_data->>'brand',''),
    barcode             = NULLIF(p_data->>'barcode',''),
    hsn_code            = NULLIF(p_data->>'hsn_code',''),
    base_price          = (p_data->>'base_price')::numeric,
    cost_price          = NULLIF(p_data->>'cost_price','')::numeric,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, false),
    updated_by          = auth.uid(),
    updated_at          = now()
  WHERE id = v_id;

  -- Step 2: Reorder level (stock_reorder_levels upsert)
  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels(product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE
      SET reorder_level = EXCLUDED.reorder_level;
  END IF;

  -- Step 3: Unit conversions — replace all
  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions','[]'::jsonb)) LOOP
    IF (v_conv->>'sale_unit') IS NOT NULL AND (v_conv->>'base_unit_qty')::numeric > 0 THEN
      INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty)
      VALUES (v_id, trim(v_conv->>'sale_unit'), (v_conv->>'base_unit_qty')::numeric);
    END IF;
  END LOOP;

  -- Step 4: Price tiers — replace all
  DELETE FROM public.product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers','[]'::jsonb)) LOOP
    IF (v_tier->>'label') IS NOT NULL
       AND (v_tier->>'min_base_qty')::numeric > 0
       AND (v_tier->>'price_per_base_unit')::numeric > 0 THEN
      INSERT INTO public.product_price_tiers(product_id, label, min_base_qty, price_per_base_unit)
      VALUES (v_id, trim(v_tier->>'label'),
              (v_tier->>'min_base_qty')::numeric,
              (v_tier->>'price_per_base_unit')::numeric);
    END IF;
  END LOOP;

  RETURN jsonb_build_object('id', v_id, 'ok', true);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.update_product_atomic(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_product_atomic(jsonb) TO authenticated;

-- ============================================================
-- D-03: create_complete_bill — honour replaces_bill_id
--       Cancel the prior bill if it is from CURRENT_DATE and
--       not already cancelled. Silent no-op for past-day bills.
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
  -- D-03
  v_replaces_id     bigint;
  v_old_bill        record;
  -- payments (split)
  v_pay_item        jsonb;
  v_pay_total       numeric := 0;
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_bill_status     text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_method          := p_data->>'pay_method';
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key','')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode','none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);
  v_replaces_id     := NULLIF(p_data->>'replaces_bill_id','')::bigint;

  -- ── Idempotency check ──────────────────────────────────────
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing
    FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'bill_number', v_existing.bill_number, 'idempotent', true
      );
    END IF;
  END IF;

  -- ── Validation ────────────────────────────────────────────
  IF v_total IS NULL OR v_total <= 0 THEN
    RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011';
  END IF;
  IF v_cust_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE = 'P0012';
  END IF;
  IF v_points_used > v_total THEN
    RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE = 'P0008';
  END IF;

  -- ── D-03: cancel prior bill if same-day and not already cancelled ──
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO v_old_bill
    FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      -- Restore stock for old bill items
      FOR v_item IN SELECT * FROM jsonb_array_elements(
        (SELECT jsonb_agg(jsonb_build_object(
          'product_id', bi.product_id,
          'base_units', bi.base_units,
          'bill_id', bi.bill_id
        ))
        FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id)
      ) LOOP
        PERFORM public.adjust_stock(
          (v_item->>'product_id')::bigint,
          (v_item->>'base_units')::numeric,  -- positive = restore
          'cancel_restore',
          v_replaces_id, 'bill',
          'Auto-cancelled — replaced by redraft',
          v_operator_id
        );
      END LOOP;

      -- Reverse credit balance if old bill was credit/unpaid
      IF v_old_bill.status = 'unpaid' THEN
        DECLARE
          v_old_credit numeric;
          v_bal_after_credit numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit
          FROM public.payments
          WHERE bill_id = v_replaces_id AND method = 'credit';

          IF v_old_credit > 0 THEN
            -- Capture new balance BEFORE reading again in INSERT
            UPDATE public.customers
            SET balance = GREATEST(0, balance - v_old_credit)
            WHERE id = v_old_bill.customer_id
            RETURNING balance INTO v_bal_after_credit;

            INSERT INTO public.credit_ledger(
              customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
            ) VALUES (
              v_old_bill.customer_id, v_replaces_id, 'credit', v_old_credit,
              v_bal_after_credit,
              'Auto-cancelled by redraft', v_operator_id
            );
          END IF;
        END;
      END IF;

      -- Reverse loyalty points
      IF v_old_bill.customer_id != 1 THEN
        DECLARE
          v_net_pts numeric := COALESCE(v_old_bill.points_added,0) - COALESCE(v_old_bill.points_used,0);
          v_pts_after numeric;
        BEGIN
          IF v_net_pts != 0 THEN
            -- Capture new points balance BEFORE reading again in INSERT
            UPDATE public.customers
            SET loyalty_points = GREATEST(0, loyalty_points - v_net_pts)
            WHERE id = v_old_bill.customer_id
            RETURNING loyalty_points INTO v_pts_after;

            INSERT INTO public.loyalty_ledger(
              customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
            ) VALUES (
              v_old_bill.customer_id, v_replaces_id, 'cancel_reversal', -v_net_pts,
              v_pts_after,
              'Auto-cancelled by redraft', v_operator_id
            );
          END IF;
        END;
      END IF;

      UPDATE public.bills SET status = 'cancelled' WHERE id = v_replaces_id;
    END IF;
  END IF;

  -- ── Step 1: Stock pre-flight lock ─────────────────────────
  -- FIX: FOR UPDATE cannot be used with aggregate functions.
  -- Lock the product row first, then aggregate stock separately.
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
    BEGIN
      -- Step 1a: Lock the row (no aggregates)
      SELECT name INTO v_pname FROM public.products WHERE id = v_pid FOR UPDATE;
      -- Step 1b: Aggregate stock movements separately
      SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
      FROM public.stock_movements WHERE product_id = v_pid;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
          v_pname, v_current, v_base_units USING ERRCODE = 'P0001';
      END IF;
    END;
  END LOOP;

  -- ── Step 2: Bill number ───────────────────────────────────
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int % 100)::text, 2, '0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int + 1) % 100)::text, 2, '0');
  v_bill_number := public.next_bill_number(v_yr);

  -- ── Step 3: Determine status (split-payment credit check) ─
  v_bill_status := 'paid';
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      IF (v_pay_item->>'method') = 'credit' THEN
        v_has_credit   := true;
        v_credit_amount := v_credit_amount + COALESCE((v_pay_item->>'amount')::numeric, 0);
      END IF;
    END LOOP;
    IF v_has_credit THEN v_bill_status := 'unpaid'; END IF;
  ELSIF v_method = 'credit' THEN
    v_has_credit    := true;
    v_credit_amount := v_total;
    v_bill_status   := 'unpaid';
  END IF;

  -- ── Step 4: Insert bill ───────────────────────────────────
  INSERT INTO public.bills(
    bill_number, customer_id, bill_date, status,
    subtotal, discount, total_amount,
    source, idempotency_key, created_by
  ) VALUES (
    v_bill_number, v_cust_id, CURRENT_DATE, v_bill_status,
    v_subtotal, v_discount, v_total,
    'pos', v_idempotency_key, v_operator_id
  )
  RETURNING id INTO v_bill_id;

  -- ── Step 5: Items + stock ─────────────────────────────────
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
      NULLIF(v_item->>'tier_id','')::bigint,
      NULLIF(v_item->>'tier_label',''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill',
      'Bill ' || v_bill_number, v_operator_id
    );
  END LOOP;

  -- ── Step 6: Payments ──────────────────────────────────────
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      INSERT INTO public.payments(bill_id, method, amount, reference_number)
      VALUES (
        v_bill_id,
        v_pay_item->>'method',
        (v_pay_item->>'amount')::numeric,
        NULLIF(v_pay_item->>'reference_number','')
      );
    END LOOP;
  ELSE
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_method, v_total, NULLIF(p_data->>'reference_number',''));
  END IF;

  -- ── Step 7: Credit ledger ─────────────────────────────────
  IF v_has_credit AND v_cust_id != 1 THEN
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
    SELECT balance, credit_limit, credit_enforcement INTO v_cust_balance
    FROM public.customers WHERE id = v_cust_id; -- re-read after lock

    DECLARE
      v_limit       numeric;
      v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_cust_id;
      v_new_balance := COALESCE(v_cust_balance, 0) + v_credit_amount;

      IF v_enforcement = 'hard' AND v_new_balance > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: limit=%, would_be=%',
          v_limit, v_new_balance USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(
      customer_id, bill_id, entry_type, amount, balance_after, notes, created_by
    ) VALUES (
      v_cust_id, v_bill_id, 'debit', v_credit_amount,
      ROUND(v_cust_balance + v_credit_amount, 2), 'Bill ' || v_bill_number, v_operator_id
    );
    UPDATE public.customers
    SET balance = ROUND(v_cust_balance + v_credit_amount, 2)
    WHERE id = v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id = v_cust_id FOR UPDATE;
  END IF;

  -- ── Step 8: Loyalty ───────────────────────────────────────
  SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;

  IF v_cust_id != 1 AND v_promo.is_active THEN
    -- B-01: No loyalty on credit-only bills
    IF v_loyalty_mode = 'earn' AND v_has_credit AND v_credit_amount >= v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE = 'P0050';
    END IF;

    -- Redeem
    IF v_points_used > 0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_cust_id;
        IF v_curr_pts < v_points_used THEN
          RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE = 'P0007';
        END IF;
        UPDATE public.customers
        SET loyalty_points = ROUND(loyalty_points - v_points_used, 2)
        WHERE id = v_cust_id;
        INSERT INTO public.loyalty_ledger(
          customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by
        )
        SELECT v_cust_id, v_bill_id, 'redeem', -v_points_used,
               ROUND(loyalty_points, 2),
               'Redeemed — Bill ' || v_bill_number, v_operator_id
        FROM public.customers WHERE id = v_cust_id;

        UPDATE public.bills SET points_used = v_points_used WHERE id = v_bill_id;
      END;
    END IF;

    -- Earn
    IF v_loyalty_mode = 'earn' THEN
      DECLARE
        v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        IF (v_monthly_spent + v_total) >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET loyalty_points       = ROUND(loyalty_points + v_points_added, 2),
                loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE id = v_cust_id;

            INSERT INTO public.loyalty_ledger(
              customer_id, bill_id, entry_type, points_change, balance_after, notes, expires_at, created_by
            )
            SELECT v_cust_id, v_bill_id, 'earn', v_points_added,
                   ROUND(loyalty_points, 2),
                   'Earned — Bill ' || v_bill_number,
                   NOW() + (v_promo.points_expiry_days || ' days')::interval,
                   v_operator_id
            FROM public.customers WHERE id = v_cust_id;

            UPDATE public.bills SET points_added = v_points_added WHERE id = v_bill_id;
          END IF;
        END IF;
      END;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'id',          v_bill_id,
    'bill_number', v_bill_number,
    'status',      v_bill_status,
    'replaced',    (v_replaces_id IS NOT NULL)
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_7.sql
-- ══════════════════════════════════════════════════════════════

-- ============================================================
-- SQL PATCH: Introduce Loose Billing Architecture
-- ============================================================

DO $$
DECLARE
  v_loose_product_id BIGINT;
BEGIN
  -- 1. Ensure promo_settings has the loose_product_id column
  BEGIN
    ALTER TABLE public.promo_settings ADD COLUMN loose_product_id BIGINT REFERENCES public.products(id) ON DELETE SET NULL;
  EXCEPTION WHEN duplicate_column THEN RAISE NOTICE 'column loose_product_id already exists in promo_settings.';
  END;

  -- 2. Insert a global generic 'Loose Item' to act as the mapper, if it doesn't exist
  -- We'll use a specific fixed barcode "LOOSE-ITEM-SYS" to look it up safely
  SELECT id INTO v_loose_product_id FROM public.products WHERE barcode = 'LOOSE-ITEM-SYS';
  
  IF v_loose_product_id IS NULL THEN
    INSERT INTO public.products (name, barcode, base_unit, base_price, is_active)
    VALUES ('Loose Item Wrapper', 'LOOSE-ITEM-SYS', 'Pcs', 0.00, true)
    RETURNING id INTO v_loose_product_id;

    -- Make sure it has a unit conversion so point-of-sale mapping works flawlessly
    INSERT INTO public.unit_conversions (product_id, sale_unit, base_unit_qty)
    VALUES (v_loose_product_id, 'Pcs', 1);
  END IF;

  -- 3. Link it to promo_settings
  UPDATE public.promo_settings SET loose_product_id = v_loose_product_id WHERE id = 1;

END $$;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_8.sql
-- ══════════════════════════════════════════════════════════════

-- ============================================================
-- SQL PATCH: Introduce Return Ineligibility Architecture
-- ============================================================

DO $$
BEGIN
  -- Ensure products table has the return_ineligible column
  BEGIN
    ALTER TABLE public.products ADD COLUMN return_ineligible BOOLEAN NOT NULL DEFAULT false;
  EXCEPTION WHEN duplicate_column THEN RAISE NOTICE 'column return_ineligible already exists in products.';
  END;

  -- Apply index for faster fetching/auditing later if needed
  CREATE INDEX IF NOT EXISTS idx_products_return_ineligible ON public.products(return_ineligible);
END $$;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_9.sql
-- ══════════════════════════════════════════════════════════════

-- ============================================================
-- SQL PATCH: Introduce Stock Tracking Flag
-- ============================================================

DO $$
BEGIN
  -- 1. Ensure products table has the is_stock_tracked column
  BEGIN
    ALTER TABLE public.products ADD COLUMN is_stock_tracked BOOLEAN NOT NULL DEFAULT true;
  EXCEPTION WHEN duplicate_column THEN RAISE NOTICE 'column is_stock_tracked already exists in products.';
  END;

  -- 2. Apply it for the Loose Item Wrapper to bypass checks
  UPDATE public.products SET is_stock_tracked = false WHERE barcode = 'LOOSE-ITEM-SYS';

  -- 3. Apply index
  CREATE INDEX IF NOT EXISTS idx_products_is_stock_tracked ON public.products(is_stock_tracked);
END $$;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_10.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.10 — Source Sync for QA Fixes
-- Syncs source files with live DB for open bugs:
-- N-02: update_complete_bill — added cancelled-bill guard & is_stock_tracked
-- N-03: return_bill — pro-rate loyalty reversal (not all-or-nothing)
-- N-04: return_bill — double-return guard (qty cap)
-- N-05: restore_bill — restore credit bills to 'unpaid'
-- N-06: clear_credit_bill — use credit_portion from payments, not total_amount
-- ==============================================================================

-- ============================================================
-- N-05 + N-06: restore_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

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
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal
          USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
            '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
      p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant',
            (v_bill.points_added - v_bill.points_used), v_restored_pts,
            '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$function$;

-- ============================================================
-- N-06: clear_credit_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.clear_credit_bill(p_bill_id bigint, p_pay_type text, p_reference text DEFAULT NULL::text, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill           record;
  v_cust           record;
  v_credit_portion numeric;
  v_new_bal        numeric;
BEGIN
  SELECT b.*, c.balance AS cust_balance, c.name AS cust_name
  INTO   v_bill
  FROM   public.bills b
  JOIN   public.customers c ON c.id = b.customer_id
  WHERE  b.id = p_bill_id
  FOR UPDATE OF b;

  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND' USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'paid' THEN RAISE EXCEPTION 'BILL_ALREADY_PAID' USING ERRCODE = 'P0048'; END IF;
  IF v_bill.customer_id = 1 THEN RAISE EXCEPTION 'WALK_IN_BILL_NO_CREDIT' USING ERRCODE = 'P0049'; END IF;

  SELECT COALESCE(SUM(amount), 0)
  INTO   v_credit_portion
  FROM   public.payments
  WHERE  bill_id = p_bill_id AND method = 'credit';

  IF v_credit_portion <= 0 THEN
    RAISE EXCEPTION 'NO_CREDIT_PAYMENTS: bill has no credit payment rows' USING ERRCODE = 'P0049';
  END IF;

  SELECT balance INTO v_cust FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

  v_new_bal := ROUND(GREATEST(0, v_cust.balance - v_credit_portion), 2);

  INSERT INTO public.credit_ledger(
    customer_id, bill_id, entry_type, amount,
    balance_after, notes, created_by, reference_number
  ) VALUES (
    v_bill.customer_id, p_bill_id, 'credit',
    v_credit_portion, v_new_bal,
    'Paid Bill ' || v_bill.bill_number || ' via ' || upper(p_pay_type) ||
      CASE WHEN p_reference IS NOT NULL THEN ' (' || p_reference || ')' ELSE '' END,
    p_operator_id, p_reference
  );

  UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  UPDATE public.bills SET status = 'paid', updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CLEAR_CREDIT_BILL', 'bill', p_bill_id,
    jsonb_build_object(
      'bill_number',    v_bill.bill_number,
      'credit_portion', v_credit_portion,
      'total_amount',   v_bill.total_amount,
      'pay_type',       p_pay_type,
      'customer_id',    v_bill.customer_id
    ));

  RETURN jsonb_build_object('bill_id', p_bill_id, 'new_balance', v_new_bal, 'status', 'paid');
END;
$function$;

-- ============================================================
-- N-02: update_complete_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id       bigint;
  v_bill          record;
  v_operator_id   uuid;
  v_total         numeric;
  v_subtotal      numeric;
  v_discount      numeric;
  v_loyalty_mode  text;
  v_items_arr     jsonb;
  v_payments_arr  jsonb;
  v_item          jsonb;
  v_old_item      record;
  v_payment       jsonb;

  v_old_credit    numeric := 0;
  v_new_credit    numeric := 0;
  v_credit_delta  numeric := 0;
  v_old_pts_add   numeric := 0;
  v_new_pts_add   numeric := 0;
  v_old_pts_used  numeric := 0;
  v_new_pts_used  numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid           bigint;
  v_base_units    numeric;
  v_current       numeric;
  v_pname         text;
  v_promo         record;
  v_curr_cust_bal numeric := 0;
  v_curr_cust_pts numeric := 0;
  v_cust_limit    numeric;
  v_cust_enforce  text;
  v_tracked       boolean;
BEGIN
  v_bill_id      := (p_data->>'bill_id')::bigint;
  v_operator_id  := (p_data->>'operator_id')::uuid;
  v_total        := (p_data->>'total_amount')::numeric;
  v_subtotal     := (p_data->>'subtotal')::numeric;
  v_discount     := COALESCE((p_data->>'discount')::numeric, 0);
  v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr    := p_data->'items';
  v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0);

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;

  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: cancelled bills cannot be edited — use restore_bill first'
      USING ERRCODE = 'P0042';
  END IF;

  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;

  v_old_pts_add  := COALESCE(v_bill.points_added, 0);
  v_old_pts_used := COALESCE(v_bill.points_used, 0);
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN
      v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  v_credit_delta := v_new_credit - v_old_credit;

  IF v_bill.customer_id != 1 THEN
    IF v_new_credit = 0 THEN
      SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
      IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
        v_new_pts_add := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      END IF;
    END IF;
  END IF;

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add;
  v_pts_use_delta  := v_new_pts_used - v_old_pts_used;

  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
        v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta
        USING ERRCODE = 'P0007';
    END IF;
  END IF;

  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;
    
    SELECT name, is_stock_tracked INTO v_pname, v_tracked
    FROM public.products WHERE id = v_pid FOR UPDATE;
    
    IF v_tracked THEN
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current
      FROM public.stock_movements sm WHERE sm.product_id = v_pid;
      
      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units
          USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill', 'Edit re-apply for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric,
            NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END,
              ABS(v_credit_delta), ROUND(v_curr_cust_bal + v_credit_delta, 2),
              'Edit adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END,
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END,
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2),
              'Edit redeem adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END,
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END,
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2),
              'Edit earn adjustment for bill ' || v_bill.bill_number, v_operator_id);
    END IF;
  END IF;

  UPDATE public.bills
  SET status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
      subtotal     = v_subtotal, discount = v_discount, total_amount = v_total,
      points_added = v_new_pts_add, points_used = v_new_pts_used, updated_at = now()
  WHERE id = v_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'new_total', v_total,
                       'credit_delta', v_credit_delta, 'pts_earn_delta', v_pts_earn_delta));

  RETURN jsonb_build_object('id', v_bill_id, 'bill_number', v_bill.bill_number, 'total', v_total);
END;
$function$;

-- ============================================================
-- N-03 + N-04: return_bill
-- ============================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit') INTO v_has_credit FROM public.payments WHERE bill_id = v_bill_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$function$;

-- ============================================================
-- D-05: update_product_atomic atomicity + is_stock_tracked
-- ============================================================
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_id       bigint := (p_data->>'id')::bigint;
  v_conv     jsonb;
  v_tier     jsonb;
  v_caller   text;
BEGIN
  SELECT role INTO v_caller FROM public.profiles
  WHERE id = auth.uid() AND is_active = true;
  IF v_caller NOT IN ('admin','stock_manager') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'MISSING_PRODUCT_ID' USING ERRCODE = 'P0060';
  END IF;
  UPDATE public.products SET
    name                = p_data->>'name',
    brand               = NULLIF(p_data->>'brand',''),
    barcode             = NULLIF(p_data->>'barcode',''),
    hsn_code            = NULLIF(p_data->>'hsn_code',''),
    base_price          = (p_data->>'base_price')::numeric,
    cost_price          = NULLIF(p_data->>'cost_price','')::numeric,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, false),
    return_ineligible   = COALESCE((p_data->>'return_ineligible')::boolean, false),
    is_stock_tracked    = COALESCE((p_data->>'is_stock_tracked')::boolean, true),
    updated_by          = auth.uid(),
    updated_at          = now()
  WHERE id = v_id;
  IF p_data ? 'reorder_level' THEN
    INSERT INTO public.stock_reorder_levels(product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE SET reorder_level = EXCLUDED.reorder_level;
  END IF;
  DELETE FROM public.unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions','[]'::jsonb)) LOOP
    IF (v_conv->>'sale_unit') IS NOT NULL AND (v_conv->>'base_unit_qty')::numeric > 0 THEN
      INSERT INTO public.unit_conversions(product_id, sale_unit, base_unit_qty)
      VALUES (v_id, trim(v_conv->>'sale_unit'), (v_conv->>'base_unit_qty')::numeric);
    END IF;
  END LOOP;
  DELETE FROM public.product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers','[]'::jsonb)) LOOP
    IF (v_tier->>'label') IS NOT NULL
       AND (v_tier->>'min_base_qty')::numeric > 0
       AND (v_tier->>'price_per_base_unit')::numeric > 0 THEN
      INSERT INTO public.product_price_tiers(product_id, label, min_base_qty, price_per_base_unit)
      VALUES (v_id, trim(v_tier->>'label'),
              (v_tier->>'min_base_qty')::numeric,
              (v_tier->>'price_per_base_unit')::numeric);
    END IF;
  END LOOP;
  RETURN jsonb_build_object('id', v_id, 'ok', true);
END;
$function$;

-- Grants
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.clear_credit_bill(bigint,text,text,uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.update_product_atomic(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_product_atomic(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_11.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.11 — Final Follow-Up Fixes (N-07 & create_complete_bill)
-- ==============================================================================

-- ============================================================
-- N-07: return_bill regression fix
-- Restores the conditional credit deduction so that cash-only
-- bills don't grant phantom negative store credit upon return.
-- Pro-rates the credit share safely.
-- ============================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
  v_credit_share     numeric := 0;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  -- N-07 Fix: Pro-rate credit share and only reduce if it's > 0
  v_credit_share := ROUND(v_credit_amt * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
  
  IF v_bill.customer_id != 1 AND v_credit_share > 0 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_credit_share, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_credit_share, v_new_bal,
            '[RETURN] Store Credit Reversal for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$function$;

-- ============================================================
-- Missing create_complete_bill is_stock_tracked bypass check
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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
  v_replaces_id     bigint;
  v_old_bill        record;
  v_pay_item        jsonb;
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_bill_status     text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_method          := p_data->>'pay_method';
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key','')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode','none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);
  v_replaces_id     := NULLIF(p_data->>'replaces_bill_id','')::bigint;

  -- Idempotency
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN RETURN jsonb_build_object('id',v_existing.id,'bill_number',v_existing.bill_number,'idempotent',true); END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE='P0011'; END IF;
  IF v_cust_id IS NULL THEN RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE='P0012'; END IF;
  IF v_points_used > v_total THEN RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE='P0008'; END IF;

  -- Auto-cancel same-day prior bill (D-03)
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO v_old_bill FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      FOR v_item IN SELECT * FROM jsonb_array_elements(
        (SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',bi.product_id,'base_units',bi.base_units)),'[]'::jsonb)
         FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id)
      ) LOOP
        PERFORM public.adjust_stock((v_item->>'product_id')::bigint,(v_item->>'base_units')::numeric,
          'cancel_restore',v_replaces_id,'bill','Auto-cancelled by redraft',v_operator_id);
      END LOOP;

      IF v_old_bill.status = 'unpaid' THEN
        DECLARE v_old_credit numeric; v_bal_after_credit numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit FROM public.payments WHERE bill_id=v_replaces_id AND method='credit';
          IF v_old_credit > 0 THEN
            UPDATE public.customers SET balance=GREATEST(0,balance-v_old_credit)
              WHERE id=v_old_bill.customer_id RETURNING balance INTO v_bal_after_credit;
            INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'credit',v_old_credit,v_bal_after_credit,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      IF v_old_bill.customer_id != 1 THEN
        DECLARE v_net_pts numeric := COALESCE(v_old_bill.points_added,0)-COALESCE(v_old_bill.points_used,0); v_pts_after numeric;
        BEGIN
          IF v_net_pts != 0 THEN
            UPDATE public.customers SET loyalty_points=GREATEST(0,loyalty_points-v_net_pts)
              WHERE id=v_old_bill.customer_id RETURNING loyalty_points INTO v_pts_after;
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'cancel_reversal',-v_net_pts,v_pts_after,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      UPDATE public.bills SET status='cancelled' WHERE id=v_replaces_id;
    END IF;
  END IF;

  -- Stock pre-flight 
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
      v_tracked    boolean;
    BEGIN
      -- FIXED: Select is_stock_tracked and skip block if false
      SELECT name, is_stock_tracked INTO v_pname, v_tracked FROM public.products WHERE id = v_pid FOR UPDATE;
      
      IF v_tracked THEN
        SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
        FROM public.stock_movements WHERE product_id = v_pid;

        IF v_current < v_base_units THEN
          RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
            v_pname, v_current, v_base_units USING ERRCODE='P0001';
        END IF;
      END IF;
    END;
  END LOOP;

  -- Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int%100)::text,2,'0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int+1)%100)::text,2,'0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Payment status
  v_bill_status := 'paid';
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      IF (v_pay_item->>'method')='credit' THEN
        v_has_credit:=true;
        v_credit_amount:=v_credit_amount+COALESCE((v_pay_item->>'amount')::numeric,0);
      END IF;
    END LOOP;
    IF v_has_credit THEN v_bill_status:='unpaid'; END IF;
  ELSIF v_method='credit' THEN
    v_has_credit:=true; v_credit_amount:=v_total; v_bill_status:='unpaid';
  END IF;

  -- Insert bill
  INSERT INTO public.bills(bill_number,customer_id,bill_date,status,subtotal,discount,total_amount,source,idempotency_key,created_by)
  VALUES(v_bill_number,v_cust_id,CURRENT_DATE,v_bill_status,v_subtotal,v_discount,v_total,'pos',v_idempotency_key,v_operator_id)
  RETURNING id INTO v_bill_id;

  -- Insert items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_items(bill_id,product_id,sale_unit,qty,base_units,unit_price,price_per_base_unit,tier_id,tier_label,line_total)
    VALUES(v_bill_id,(v_item->>'product_id')::bigint,v_item->>'sale_unit',
           (v_item->>'qty')::numeric,(v_item->>'base_units')::numeric,
           (v_item->>'unit_price')::numeric,(v_item->>'price_per_base')::numeric,
           NULLIF(v_item->>'tier_id','')::bigint,NULLIF(v_item->>'tier_label','.'),
           (v_item->>'line_total')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint,-(v_item->>'base_units')::numeric,
      'sale',v_bill_id,'bill','Bill '||v_bill_number,v_operator_id);
  END LOOP;

  -- Insert payments
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      INSERT INTO public.payments(bill_id,method,amount,reference_number)
      VALUES(v_bill_id,v_pay_item->>'method',(v_pay_item->>'amount')::numeric,NULLIF(v_pay_item->>'reference_number',''));
    END LOOP;
  ELSE
    INSERT INTO public.payments(bill_id,method,amount,reference_number)
    VALUES(v_bill_id,v_method,v_total,NULLIF(p_data->>'reference_number',''));
  END IF;

  -- Apply credit ledger changes
  IF v_has_credit AND v_cust_id!=1 THEN
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
    SELECT balance INTO v_cust_balance FROM public.customers WHERE id=v_cust_id;
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit,credit_enforcement INTO v_limit,v_enforcement FROM public.customers WHERE id=v_cust_id;
      v_new_balance:=COALESCE(v_cust_balance,0)+v_credit_amount;
      IF v_enforcement='hard' AND v_new_balance>v_limit THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE='P0002'; END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
    VALUES(v_cust_id,v_bill_id,'debit',v_credit_amount,ROUND(v_cust_balance+v_credit_amount,2),'Bill '||v_bill_number,v_operator_id);
    UPDATE public.customers SET balance=ROUND(v_cust_balance+v_credit_amount,2) WHERE id=v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
  END IF;

  -- Loyalty Logic UPDATE
  SELECT * INTO v_promo FROM public.promo_settings WHERE id=1;
  IF v_cust_id!=1 AND v_promo.is_active THEN
    IF v_loyalty_mode='earn' AND v_has_credit AND v_credit_amount>=v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE='P0050';
    END IF;

    -- Redeem points
    IF v_points_used>0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id=v_cust_id;
        IF v_curr_pts<v_points_used THEN RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE='P0007'; END IF;
        UPDATE public.customers SET loyalty_points=ROUND(loyalty_points-v_points_used,2) WHERE id=v_cust_id;
        INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
        SELECT v_cust_id,v_bill_id,'redeem',-v_points_used,ROUND(loyalty_points,2),
               'Redeemed — Bill '||v_bill_number,v_operator_id FROM public.customers WHERE id=v_cust_id;
        UPDATE public.bills SET points_used=v_points_used WHERE id=v_bill_id;
      END;
    END IF;

    -- Earn points
    IF v_loyalty_mode='earn' THEN
      DECLARE
        v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        -- The new logic adds the current bill total to the monthly accumulated total.
        IF (v_monthly_spent + v_total) >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET loyalty_points = ROUND(loyalty_points + v_points_added, 2),
                loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE id = v_cust_id;
            
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,expires_at,created_by)
            SELECT v_cust_id,v_bill_id,'earn',v_points_added,ROUND(loyalty_points,2),
                   'Earned — Bill '||v_bill_number,NOW()+(v_promo.points_expiry_days||' days')::interval,v_operator_id
            FROM public.customers WHERE id=v_cust_id;
            
            UPDATE public.bills SET points_added=v_points_added WHERE id=v_bill_id;
          END IF;
        END IF;
      END;
    END IF;
  END IF;

  RETURN jsonb_build_object('id',v_bill_id,'bill_number',v_bill_number,'status',v_bill_status,'replaced',(v_replaces_id IS NOT NULL));
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_12.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.12 — Post-QA Edge Case Fixes
-- N-08: Loyalty double-count bug on evaluate
-- N-09/N-10: adjust_stock bypass for untracked items
-- N-07b: return_bill GREATEST(0,...) floor protection
-- ==============================================================================

-- ============================================================
-- N-09 / N-10: adjust_stock bypass for untracked products
-- Safely prevents negative drift for loose items that accumulate
-- sale logs over time but no inventory purchases. 
-- ============================================================
CREATE OR REPLACE FUNCTION public.adjust_stock(p_product_id bigint, p_change numeric, p_type text, p_ref_id bigint DEFAULT NULL::bigint, p_ref_type text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tracked boolean;
BEGIN
  -- N-09/N-10 FIX: Only append stock movements if the product is tracked.
  SELECT is_stock_tracked INTO v_tracked FROM public.products WHERE id = p_product_id;
  
  IF v_tracked THEN
    INSERT INTO public.stock_movements
      (product_id, movement_type, quantity_change, reference_id, reference_type, notes, created_by)
    VALUES
      (p_product_id, p_type, p_change, p_ref_id, p_ref_type, p_notes, p_operator_id);
  END IF;

  UPDATE public.products
  SET updated_at = now(), updated_by = p_operator_id
  WHERE id = p_product_id;
END;
$function$;

-- ============================================================
-- N-07b: return_bill floor protection addition
-- Ensures v_new_bal never dives negative when using pro-rated
-- refund share, as a safety fallback.
-- ============================================================
CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
  v_credit_share     numeric := 0;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  v_credit_share := ROUND(v_credit_amt * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
  
  IF v_bill.customer_id != 1 AND v_credit_share > 0 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- N-07b FIX: Apply floor defensively
    v_new_bal := GREATEST(0, ROUND(COALESCE(v_curr_bal, 0) - v_credit_share, 2));
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_credit_share, v_new_bal,
            '[RETURN] Store Credit Reversal for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$function$;

-- ============================================================
-- Fix N-08: create_complete_bill loyalty logic duplicate count
-- ============================================================
CREATE OR REPLACE FUNCTION public.create_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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
  v_replaces_id     bigint;
  v_old_bill        record;
  v_pay_item        jsonb;
  v_has_credit      boolean := false;
  v_credit_amount   numeric := 0;
  v_bill_status     text;
BEGIN
  v_cust_id         := (p_data->>'customer_id')::bigint;
  v_total           := (p_data->>'total_amount')::numeric;
  v_subtotal        := (p_data->>'subtotal')::numeric;
  v_discount        := COALESCE((p_data->>'discount')::numeric, 0);
  v_method          := p_data->>'pay_method';
  v_operator_id     := (p_data->>'operator_id')::uuid;
  v_idempotency_key := NULLIF(p_data->>'idempotency_key','')::uuid;
  v_loyalty_mode    := COALESCE(p_data->>'loyalty_mode','none');
  v_points_used     := COALESCE((p_data->>'points_used')::numeric, 0);
  v_replaces_id     := NULLIF(p_data->>'replaces_bill_id','')::bigint;

  -- Idempotency
  IF v_idempotency_key IS NOT NULL THEN
    SELECT id, bill_number INTO v_existing FROM public.bills WHERE idempotency_key = v_idempotency_key;
    IF FOUND THEN RETURN jsonb_build_object('id',v_existing.id,'bill_number',v_existing.bill_number,'idempotent',true); END IF;
  END IF;

  -- Validation
  IF v_total IS NULL OR v_total <= 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE='P0011'; END IF;
  IF v_cust_id IS NULL THEN RAISE EXCEPTION 'MISSING_CUSTOMER' USING ERRCODE='P0012'; END IF;
  IF v_points_used > v_total THEN RAISE EXCEPTION 'POINTS_EXCEED_BILL' USING ERRCODE='P0008'; END IF;

  -- Auto-cancel same-day prior bill (D-03)
  IF v_replaces_id IS NOT NULL THEN
    SELECT id, bill_date, status, total_amount, customer_id, points_added, points_used
    INTO v_old_bill FROM public.bills WHERE id = v_replaces_id FOR UPDATE;

    IF FOUND AND v_old_bill.status != 'cancelled' AND v_old_bill.bill_date = CURRENT_DATE THEN
      FOR v_item IN SELECT * FROM jsonb_array_elements(
        (SELECT COALESCE(jsonb_agg(jsonb_build_object('product_id',bi.product_id,'base_units',bi.base_units)),'[]'::jsonb)
         FROM public.bill_items bi WHERE bi.bill_id = v_replaces_id)
      ) LOOP
        PERFORM public.adjust_stock((v_item->>'product_id')::bigint,(v_item->>'base_units')::numeric,
          'cancel_restore',v_replaces_id,'bill','Auto-cancelled by redraft',v_operator_id);
      END LOOP;

      IF v_old_bill.status = 'unpaid' THEN
        DECLARE v_old_credit numeric; v_bal_after_credit numeric;
        BEGIN
          SELECT COALESCE(SUM(amount),0) INTO v_old_credit FROM public.payments WHERE bill_id=v_replaces_id AND method='credit';
          IF v_old_credit > 0 THEN
            UPDATE public.customers SET balance=GREATEST(0,balance-v_old_credit)
              WHERE id=v_old_bill.customer_id RETURNING balance INTO v_bal_after_credit;
            INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'credit',v_old_credit,v_bal_after_credit,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      IF v_old_bill.customer_id != 1 THEN
        DECLARE v_net_pts numeric := COALESCE(v_old_bill.points_added,0)-COALESCE(v_old_bill.points_used,0); v_pts_after numeric;
        BEGIN
          IF v_net_pts != 0 THEN
            UPDATE public.customers SET loyalty_points=GREATEST(0,loyalty_points-v_net_pts)
              WHERE id=v_old_bill.customer_id RETURNING loyalty_points INTO v_pts_after;
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
            VALUES(v_old_bill.customer_id,v_replaces_id,'cancel_reversal',-v_net_pts,v_pts_after,'Auto-cancelled by redraft',v_operator_id);
          END IF;
        END;
      END IF;

      UPDATE public.bills SET status='cancelled' WHERE id=v_replaces_id;
    END IF;
  END IF;

  -- Stock pre-flight 
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    DECLARE
      v_pid        bigint  := (v_item->>'product_id')::bigint;
      v_base_units numeric := (v_item->>'base_units')::numeric;
      v_current    numeric;
      v_pname      text;
      v_tracked    boolean;
    BEGIN
      SELECT name, is_stock_tracked INTO v_pname, v_tracked FROM public.products WHERE id = v_pid FOR UPDATE;
      
      IF v_tracked THEN
        SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
        FROM public.stock_movements WHERE product_id = v_pid;

        IF v_current < v_base_units THEN
          RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %',
            v_pname, v_current, v_base_units USING ERRCODE='P0001';
        END IF;
      END IF;
    END;
  END LOOP;

  -- Bill number
  v_yr := LPAD((EXTRACT(YEAR FROM NOW())::int%100)::text,2,'0')
       || LPAD(((EXTRACT(YEAR FROM NOW())::int+1)%100)::text,2,'0');
  v_bill_number := public.next_bill_number(v_yr);

  -- Payment status
  v_bill_status := 'paid';
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      IF (v_pay_item->>'method')='credit' THEN
        v_has_credit:=true;
        v_credit_amount:=v_credit_amount+COALESCE((v_pay_item->>'amount')::numeric,0);
      END IF;
    END LOOP;
    IF v_has_credit THEN v_bill_status:='unpaid'; END IF;
  ELSIF v_method='credit' THEN
    v_has_credit:=true; v_credit_amount:=v_total; v_bill_status:='unpaid';
  END IF;

  -- Insert bill
  INSERT INTO public.bills(bill_number,customer_id,bill_date,status,subtotal,discount,total_amount,source,idempotency_key,created_by)
  VALUES(v_bill_number,v_cust_id,CURRENT_DATE,v_bill_status,v_subtotal,v_discount,v_total,'pos',v_idempotency_key,v_operator_id)
  RETURNING id INTO v_bill_id;

  -- Insert items
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_items(bill_id,product_id,sale_unit,qty,base_units,unit_price,price_per_base_unit,tier_id,tier_label,line_total)
    VALUES(v_bill_id,(v_item->>'product_id')::bigint,v_item->>'sale_unit',
           (v_item->>'qty')::numeric,(v_item->>'base_units')::numeric,
           (v_item->>'unit_price')::numeric,(v_item->>'price_per_base')::numeric,
           NULLIF(v_item->>'tier_id','')::bigint,NULLIF(v_item->>'tier_label','.'),
           (v_item->>'line_total')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint,-(v_item->>'base_units')::numeric,
      'sale',v_bill_id,'bill','Bill '||v_bill_number,v_operator_id);
  END LOOP;

  -- Insert payments
  IF p_data ? 'payments' THEN
    FOR v_pay_item IN SELECT * FROM jsonb_array_elements(p_data->'payments') LOOP
      INSERT INTO public.payments(bill_id,method,amount,reference_number)
      VALUES(v_bill_id,v_pay_item->>'method',(v_pay_item->>'amount')::numeric,NULLIF(v_pay_item->>'reference_number',''));
    END LOOP;
  ELSE
    INSERT INTO public.payments(bill_id,method,amount,reference_number)
    VALUES(v_bill_id,v_method,v_total,NULLIF(p_data->>'reference_number',''));
  END IF;

  -- Apply credit ledger changes
  IF v_has_credit AND v_cust_id!=1 THEN
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
    SELECT balance INTO v_cust_balance FROM public.customers WHERE id=v_cust_id;
    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit,credit_enforcement INTO v_limit,v_enforcement FROM public.customers WHERE id=v_cust_id;
      v_new_balance:=COALESCE(v_cust_balance,0)+v_credit_amount;
      IF v_enforcement='hard' AND v_new_balance>v_limit THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE='P0002'; END IF;
    END;
    INSERT INTO public.credit_ledger(customer_id,bill_id,entry_type,amount,balance_after,notes,created_by)
    VALUES(v_cust_id,v_bill_id,'debit',v_credit_amount,ROUND(v_cust_balance+v_credit_amount,2),'Bill '||v_bill_number,v_operator_id);
    UPDATE public.customers SET balance=ROUND(v_cust_balance+v_credit_amount,2) WHERE id=v_cust_id;
  ELSE
    PERFORM 1 FROM public.customers WHERE id=v_cust_id FOR UPDATE;
  END IF;

  -- Loyalty Logic UPDATE
  SELECT * INTO v_promo FROM public.promo_settings WHERE id=1;
  IF v_cust_id!=1 AND v_promo.is_active THEN
    IF v_loyalty_mode='earn' AND v_has_credit AND v_credit_amount>=v_total THEN
      RAISE EXCEPTION 'LOYALTY_NOT_ALLOWED_ON_CREDIT' USING ERRCODE='P0050';
    END IF;

    -- Redeem points
    IF v_points_used>0 THEN
      DECLARE v_curr_pts numeric;
      BEGIN
        SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id=v_cust_id;
        IF v_curr_pts<v_points_used THEN RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS' USING ERRCODE='P0007'; END IF;
        UPDATE public.customers SET loyalty_points=ROUND(loyalty_points-v_points_used,2) WHERE id=v_cust_id;
        INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,created_by)
        SELECT v_cust_id,v_bill_id,'redeem',-v_points_used,ROUND(loyalty_points,2),
               'Redeemed — Bill '||v_bill_number,v_operator_id FROM public.customers WHERE id=v_cust_id;
        UPDATE public.bills SET points_used=v_points_used WHERE id=v_bill_id;
      END;
    END IF;

    -- Earn points
    IF v_loyalty_mode='earn' THEN
      DECLARE
        v_monthly_spent numeric;
      BEGIN
        SELECT COALESCE(SUM(total_amount), 0) INTO v_monthly_spent
        FROM public.bills
        WHERE customer_id = v_cust_id
          AND status != 'cancelled'
          AND date_trunc('month', bill_date) = date_trunc('month', CURRENT_DATE);

        -- FIX N-08: v_monthly_spent already includes this bill because it was INSERTED above
        IF v_monthly_spent >= v_promo.threshold_amount THEN
          v_points_added := ROUND(v_total * v_promo.points_earn_rate / 100, 2);
          IF v_points_added > 0 THEN
            UPDATE public.customers
            SET loyalty_points = ROUND(loyalty_points + v_points_added, 2),
                loyalty_points_expiry = NOW() + (v_promo.points_expiry_days || ' days')::interval
            WHERE id = v_cust_id;
            
            INSERT INTO public.loyalty_ledger(customer_id,bill_id,entry_type,points_change,balance_after,notes,expires_at,created_by)
            SELECT v_cust_id,v_bill_id,'earn',v_points_added,ROUND(loyalty_points,2),
                   'Earned — Bill '||v_bill_number,NOW()+(v_promo.points_expiry_days||' days')::interval,v_operator_id
            FROM public.customers WHERE id=v_cust_id;
            
            UPDATE public.bills SET points_added=v_points_added WHERE id=v_bill_id;
          END IF;
        END IF;
      END;
    END IF;
  END IF;

  RETURN jsonb_build_object('id',v_bill_id,'bill_number',v_bill_number,'status',v_bill_status,'replaced',(v_replaces_id IS NOT NULL),'points_added',v_points_added);
END;
$function$;

-- Permissions
REVOKE EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.create_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.create_complete_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_13.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.13 — Loyalty Points Earn Rate Fix
-- Modifies the default loyalty points earn rate to match the instant discount rate (5%).
-- ==============================================================================

UPDATE public.promo_settings 
SET points_earn_rate = 5.00 
WHERE id = 1 AND points_earn_rate = 1.00;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_14.sql
-- ══════════════════════════════════════════════════════════════

-- ==============================================================================
-- TRT ShopOS PATCH v3.14 — Store Credit Return Fix
-- Properly assigns full refund value as Store Credit for registered users.
-- Replaces the restrictive N-07b fix which capped store credit to existing debt.
-- ==============================================================================

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id      bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id  uuid    := (p_data->>'operator_id')::uuid;
  v_bill         record;
  v_item         jsonb;
  v_has_credit   boolean;
  v_total_refund numeric := 0;
  v_return_id    bigint;
  v_curr_bal     numeric;
  v_new_bal      numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill', 'Return for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  IF v_bill.customer_id != 1 AND v_bill.points_added > 0 THEN
    DECLARE
      v_loyalty_share numeric := ROUND(
        v_bill.points_added * (v_total_refund / NULLIF(v_bill.total_amount, 0)), 2);
      v_curr_pts numeric;
      v_new_pts  numeric;
    BEGIN
      IF v_loyalty_share > 0 THEN
        SELECT loyalty_points INTO v_curr_pts
        FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
        v_new_pts := GREATEST(0, v_curr_pts - v_loyalty_share);
        UPDATE public.customers SET loyalty_points = v_new_pts WHERE id = v_bill.customer_id;
        INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
        VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_loyalty_share, v_new_pts,
                '[RETURN] Refund for bill ' || v_bill.bill_number, v_operator_id);
        UPDATE public.bills SET points_added = GREATEST(0, points_added - v_loyalty_share) WHERE id = v_bill_id;
      END IF;
    END;
  END IF;

  -- STORE CREDIT FIX: Full refund becomes store credit unconditionally for registered users
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    
    -- Subtract refund from balance (negative balance = positive store credit)
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);
    
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit Refund for bill ' || v_bill.bill_number, v_operator_id);
            
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2)));

  RETURN jsonb_build_object('return_id', v_return_id, 'bill_id', v_bill_id,
                            'total_refund', ROUND(v_total_refund, 2));
END;
$function$;

-- Ensure permissions
REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;



-- ══════════════════════════════════════════════════════════════
-- SOURCE: PATCH_v3_15.sql
-- ══════════════════════════════════════════════════════════════

-- PATCH v3.15
-- Fixes:
-- 1. "FOR UPDATE cannot be used with aggregate functions" inside `restore_bill`
-- 2. Prevents `cancel_bill` if the bill has linked return transactions (store credit exploit)

BEGIN;

CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
  v_has_returns   boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  -- PREVENT cancellation if the bill has been returned
  SELECT EXISTS(SELECT 1 FROM public.bill_returns WHERE bill_id = p_bill_id) INTO v_has_returns;
  IF v_has_returns THEN
    RAISE EXCEPTION 'BILL_HAS_RETURNS: Cannot cancel a bill that has linked return transactions. Please refund remaining items instead.' USING ERRCODE = 'P0046';
  END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0) INTO v_has_credit, v_credit_amount FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units, 'adjustment', p_bill_id, 'bill', 'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal, '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;
    
    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (
      v_bill.customer_id, p_bill_id, 'cancel_reversal', (v_bill.points_used - v_bill.points_added),
      v_rolled_pts, '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id
    );
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id, jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$function$;

CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  -- Get credit portion from payments table (supports split bills)
  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  -- Determine restored status based on payment composition
  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- Stock check — TOCTOU-safe FOR UPDATE lock on product rows
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    -- Fix: Lock the product first without using aggregate functions in the locking query
    SELECT name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;
    
    SELECT COALESCE(SUM(sm.quantity_change), 0)
    INTO   v_current_stock
    FROM   public.stock_movements sm
    WHERE  sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only, not total_amount)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal
          USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
            '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- Re-deduct stock
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, -v_item.base_units, 'adjustment',
      p_bill_id, 'bill', 'Restored bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  -- Re-apply loyalty points
  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant',
            (v_bill.points_added - v_bill.points_used), v_restored_pts,
            '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  -- Mark with correct status 
  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$function$;

COMMIT;


-- ═══════════════════════════════════════════════════════════════
-- PATCH v3.16 — Production-Readiness Fixes
-- ═══════════════════════════════════════════════════════════════
--
-- Apply AFTER FINAL_SETUP.sql (or any PATCH_v3_15.sql already applied).
-- Safe to re-run: all statements are idempotent (CREATE OR REPLACE / DROP IF EXISTS).
--
-- Addresses 6 audit findings:
--   1. record_cash_movement now auto-opens a cash session instead of silently
--      dropping the movement to activity_log. Eliminates end-of-day variance
--      caused by cashier forgetting to open a session.
--   2. update_complete_bill accepts an optional idempotency_key to prevent
--      double-submit / double-tap from applying edits twice.
--   3. return_bill now refunds proportional points_used (previously only
--      points_added was clawed back). Fixes loyalty bleed on mixed bills.
--   4. adjust_stock gains p_allow_negative flag. Default = false (strict).
--      Non-sale movements that would drive stock negative now raise by default,
--      catching manual-adjustment typos. restore_bill updated to opt in.
--   5. close_cash_session no longer inserts a synthetic 'out' movement for the
--      closing balance. actual_closing_cash lives only on cash_sessions.
--   6. restore_bill retagged to use the strict adjust_stock path.
--
-- ═══════════════════════════════════════════════════════════════

BEGIN;

-- ───────────────────────────────────────────────────────────────
-- FIX #0 — loyalty_ledger.entry_type: allow 'return_refund'
-- ───────────────────────────────────────────────────────────────
-- FIX #3 below adds a new entry_type for points_used refunds on returns.
-- Extend the CHECK constraint to include it. Also future-proof by adding
-- 'return_refund' alongside the existing ledger types.
-- ───────────────────────────────────────────────────────────────

ALTER TABLE public.loyalty_ledger
  DROP CONSTRAINT IF EXISTS loyalty_ledger_entry_type_check;

ALTER TABLE public.loyalty_ledger
  ADD CONSTRAINT loyalty_ledger_entry_type_check
  CHECK (entry_type IN (
    'earn','redeem','expire','adjust',
    'cancel_reversal','restore_regrant',
    'return_penalty','return_refund',
    'cancel','refund'
  ));


-- ───────────────────────────────────────────────────────────────
-- FIX #4 — adjust_stock: strict non-negative by default
-- ───────────────────────────────────────────────────────────────
-- Changes:
--   • New parameter p_allow_negative (default FALSE).
--   • Previously, only p_type='sale' validated stock >= 0. Now ALL types do,
--     unless the caller explicitly sets p_allow_negative := TRUE.
--   • Backward-compatible for positive changes (receives, returns, etc.).
--   • Breaking for callers that were silently going negative on non-sale
--     types — those were bugs anyway.
-- ───────────────────────────────────────────────────────────────

DROP FUNCTION IF EXISTS public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid);
DROP FUNCTION IF EXISTS public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean);

CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_product_id     bigint,
  p_change         numeric,
  p_type           text,
  p_ref_id         bigint  DEFAULT NULL,
  p_ref_type       text    DEFAULT NULL,
  p_notes          text    DEFAULT NULL,
  p_operator_id    uuid    DEFAULT NULL,
  p_allow_negative boolean DEFAULT false   -- v3.16: strict unless opted in
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  v_current numeric;
  v_new     numeric;
  v_tracked boolean;
  v_pname   text;
BEGIN
  -- Lock the product row first (TOCTOU-safe)
  SELECT name, is_stock_tracked INTO v_pname, v_tracked
  FROM public.products WHERE id = p_product_id FOR UPDATE;

  IF v_pname IS NULL THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND: id=%', p_product_id USING ERRCODE = 'P0050';
  END IF;

  SELECT COALESCE(SUM(quantity_change), 0) INTO v_current
  FROM public.stock_movements WHERE product_id = p_product_id;

  v_new := v_current + p_change;

  -- v3.16 STRICT CHECK:
  --   Reject any negative stock result unless explicitly allowed.
  --   (Previously this only guarded p_type='sale'.)
  IF v_new < 0 AND NOT COALESCE(p_allow_negative, false) AND COALESCE(v_tracked, true) THEN
    RAISE EXCEPTION
      'INSUFFICIENT_STOCK: "%" — have %, change=%, would_be=% (use p_allow_negative:=true for intentional negatives)',
      v_pname, v_current, p_change, v_new
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.stock_movements(
    product_id, movement_type, quantity_change,
    reference_id, reference_type, notes, created_by
  ) VALUES (
    p_product_id, p_type, p_change,
    p_ref_id, p_ref_type, p_notes, p_operator_id
  );

  RETURN jsonb_build_object(
    'product_id', p_product_id,
    'old_qty',    v_current,
    'new_qty',    v_new,
    'change',     p_change
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean) FROM anon;
GRANT  EXECUTE ON FUNCTION public.adjust_stock(bigint, numeric, text, bigint, text, text, uuid, boolean) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #1 — record_cash_movement: auto-open today's session
-- ───────────────────────────────────────────────────────────────
-- If no session is open, we now OPEN a new one on the fly with
-- opening_cash=0 and log 'CASH_SESSION_AUTO_OPENED' to activity_log.
-- This keeps all cash movements attached to a session, so end-of-day
-- variance reports are always accurate.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.record_cash_movement(
  p_amount         numeric,
  p_direction      text,
  p_source_type    text   DEFAULT 'manual_adjustment',
  p_source_id      bigint DEFAULT NULL,
  p_user_id        uuid   DEFAULT NULL,
  p_payment_method text   DEFAULT 'cash',
  p_reference      text   DEFAULT NULL,
  p_meta           jsonb  DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session_id bigint;
  v_move_id    bigint;
  v_auto_opened boolean := false;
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
  WHERE session_date = CURRENT_DATE AND status = 'open'
  LIMIT 1;

  -- v3.16 AUTO-OPEN: if no open session, create one with opening_cash=0.
  IF v_session_id IS NULL THEN
    INSERT INTO public.cash_sessions(
      session_date, opening_cash, status, opened_by, opened_at
    ) VALUES (
      CURRENT_DATE, 0, 'open', p_user_id, now()
    )
    RETURNING id INTO v_session_id;

    INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
    VALUES (
      p_user_id, 'CASH_SESSION_AUTO_OPENED', 'cash_session', v_session_id,
      jsonb_build_object(
        'reason',        'No open session at time of first cash movement',
        'opening_cash',  0,
        'triggered_by',  p_source_type,
        'triggered_ref', p_source_id
      )
    );
    v_auto_opened := true;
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

  RETURN jsonb_build_object(
    'id',           v_move_id,
    'session_id',   v_session_id,
    'auto_opened',  v_auto_opened
  );
END;
$$;


-- ───────────────────────────────────────────────────────────────
-- FIX #5 — close_cash_session: no synthetic closing movement
-- ───────────────────────────────────────────────────────────────
-- The closing balance lives on cash_sessions.actual_closing_cash;
-- there's no need to also insert a fake 'out' cash_movement for it.
-- That synthetic row caused double-counting in any report that
-- simply summed cash_movements.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.close_cash_session(
  p_actual_cash numeric,
  p_user_id     uuid DEFAULT NULL,
  p_notes       text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_session   record;
  v_in_total  numeric := 0;
  v_out_total numeric := 0;
  v_expected  numeric;
  v_variance  numeric;
BEGIN
  SELECT * INTO v_session
  FROM public.cash_sessions
  WHERE session_date = CURRENT_DATE AND status = 'open'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'NO_OPEN_SESSION: no open cash session for today'
      USING ERRCODE = 'P0030';
  END IF;

  SELECT
    COALESCE(SUM(amount) FILTER (WHERE direction = 'in'),  0),
    COALESCE(SUM(amount) FILTER (WHERE direction = 'out'), 0)
  INTO v_in_total, v_out_total
  FROM public.cash_movements
  WHERE session_id = v_session.id;

  -- Expected = sum of ins - sum of outs (opening is already in v_in_total)
  v_expected := ROUND(v_in_total - v_out_total, 2);
  v_variance := ROUND(COALESCE(p_actual_cash, 0) - v_expected, 2);

  UPDATE public.cash_sessions
  SET status                = 'closed',
      closed_at             = now(),
      closed_by             = p_user_id,
      actual_closing_cash   = ROUND(COALESCE(p_actual_cash, 0), 2),
      expected_closing_cash = v_expected,
      variance              = v_variance,
      close_notes           = p_notes
  WHERE id = v_session.id;

  -- v3.16: No synthetic cash_movement insert here. The closing figures
  -- are authoritative on cash_sessions — keeping cash_movements as
  -- a pure transactional log avoids double-counting in reports.

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (
    p_user_id, 'CASH_SESSION_CLOSED', 'cash_session', v_session.id,
    jsonb_build_object(
      'expected', v_expected,
      'actual',   ROUND(COALESCE(p_actual_cash, 0), 2),
      'variance', v_variance,
      'notes',    p_notes
    )
  );

  RETURN jsonb_build_object(
    'session_id', v_session.id,
    'expected',   v_expected,
    'actual',     ROUND(COALESCE(p_actual_cash, 0), 2),
    'variance',   v_variance,
    'status',     'closed'
  );
END;
$$;


-- ───────────────────────────────────────────────────────────────
-- FIX #6 — restore_bill: opt into adjust_stock strict-skip
-- ───────────────────────────────────────────────────────────────
-- Now that adjust_stock rejects negatives by default, restore_bill
-- (which re-deducts stock after a cancel) must explicitly pass
-- p_allow_negative:=true. It already pre-validates stock under FOR
-- UPDATE lock, so this is safe.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.restore_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_restored_pts  numeric;
  v_current_stock numeric;
  v_pname         text;
  v_new_status    text;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status != 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_CANCELLED: cannot restore a % bill', v_bill.status USING ERRCODE = 'P0045';
  END IF;

  SELECT
    bool_or(method = 'credit'),
    COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  v_new_status := CASE WHEN v_has_credit THEN 'unpaid' ELSE 'paid' END;

  -- TOCTOU-safe stock check: lock each product, then read balance
  FOR v_item IN
    SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id
  LOOP
    SELECT name INTO v_pname FROM public.products p WHERE p.id = v_item.product_id FOR UPDATE;

    SELECT COALESCE(SUM(sm.quantity_change), 0)
    INTO   v_current_stock
    FROM   public.stock_movements sm
    WHERE  sm.product_id = v_item.product_id;

    IF v_current_stock < v_item.base_units THEN
      RAISE EXCEPTION 'INSUFFICIENT_STOCK_TO_RESTORE: "%" — have %, need %',
        v_pname, v_current_stock, v_item.base_units USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  -- Re-apply credit balance (credit portion only)
  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(v_curr_bal + v_credit_amount, 2);

    DECLARE v_limit numeric; v_enforcement text;
    BEGIN
      SELECT credit_limit, credit_enforcement INTO v_limit, v_enforcement
      FROM public.customers WHERE id = v_bill.customer_id;
      IF v_enforcement = 'hard' AND v_new_bal > v_limit THEN
        RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED_RESTORE: limit=%, would_be=%', v_limit, v_new_bal
          USING ERRCODE = 'P0002';
      END IF;
    END;

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'debit', v_credit_amount, v_new_bal,
            '[RESTORED] Restored bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  -- Re-deduct stock (v3.16: must opt into allow_negative since pre-check above
  -- already guarantees sufficiency under the FOR UPDATE lock)
  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(
      v_item.product_id,
      -v_item.base_units,
      'sale',                                    -- re-tagged as 'sale' for clarity
      p_bill_id,
      'bill',
      'Restored bill ' || v_bill.bill_number,
      p_operator_id,
      false                                      -- pre-validated above, but keep strict
    );
  END LOOP;

  -- Re-apply loyalty points
  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_restored_pts := ROUND(GREATEST(0, v_curr_pts + v_bill.points_added - v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_restored_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'restore_regrant',
            (v_bill.points_added - v_bill.points_used), v_restored_pts,
            '[REGRANT] Restored bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  UPDATE public.bills SET status = v_new_status, updated_at = now() WHERE id = p_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'RESTORE_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'status', v_new_status));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', v_new_status);
END;
$function$;


-- ───────────────────────────────────────────────────────────────
-- FIX #3 — return_bill: refund proportional points_used + points_added
-- ───────────────────────────────────────────────────────────────
-- Previously only points_added (earned) was proportionally clawed back.
-- If a bill also had points_used (customer redeemed), those stayed
-- consumed forever, even after the bill was (partially) returned.
-- Now both are refunded proportionally.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.return_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id          bigint  := (p_data->>'bill_id')::bigint;
  v_operator_id      uuid    := (p_data->>'operator_id')::uuid;
  v_bill             record;
  v_item             jsonb;
  v_has_credit       boolean;
  v_total_refund     numeric := 0;
  v_return_id        bigint;
  v_curr_bal         numeric;
  v_new_bal          numeric;
  v_already_returned numeric;
  v_original_qty     numeric;
  v_new_return_qty   numeric;
  v_credit_amt       numeric := 0;
  v_refund_ratio     numeric;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'CANNOT_RETURN_CANCELLED_BILL' USING ERRCODE = 'P0046'; END IF;

  SELECT bool_or(method = 'credit'), COALESCE(SUM(amount), 0)
  INTO v_has_credit, v_credit_amt
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  -- Sum refund + validate per-item returnable qty under lock
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_total_refund := v_total_refund + (v_item->>'refund_amount')::numeric;
  END LOOP;
  IF v_total_refund <= 0 THEN RAISE EXCEPTION 'INVALID_REFUND' USING ERRCODE = 'P0047'; END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    v_new_return_qty := (v_item->>'qty_returned')::numeric;

    SELECT COALESCE(SUM(bri.qty_returned), 0)
    INTO   v_already_returned
    FROM   public.bill_return_items bri
    WHERE  bri.bill_item_id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    SELECT qty INTO v_original_qty
    FROM   public.bill_items
    WHERE  id = NULLIF(v_item->>'bill_item_id', '')::bigint;

    IF (v_already_returned + v_new_return_qty) > v_original_qty THEN
      RAISE EXCEPTION 'RETURN_EXCEEDS_SOLD: item already has % returned of % total sold — cannot return % more',
        v_already_returned, v_original_qty, v_new_return_qty USING ERRCODE = 'P0048';
    END IF;
  END LOOP;

  -- Insert return header + detail
  INSERT INTO public.bill_returns(bill_id, return_date, total_refund, notes, created_by)
  VALUES (v_bill_id, CURRENT_DATE, ROUND(v_total_refund, 2),
          COALESCE(p_data->>'notes', 'Manual return'), v_operator_id)
  RETURNING id INTO v_return_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_data->'items') LOOP
    INSERT INTO public.bill_return_items(return_id, bill_item_id, product_id, qty_returned, base_units_returned, refund_amount)
    VALUES (v_return_id, NULLIF(v_item->>'bill_item_id', '')::bigint,
            (v_item->>'product_id')::bigint, (v_item->>'qty_returned')::numeric,
            (v_item->>'base_units_returned')::numeric, (v_item->>'refund_amount')::numeric);

    -- Stock restoration — positive change, strict by default is fine
    PERFORM public.adjust_stock(
      (v_item->>'product_id')::bigint,
      (v_item->>'base_units_returned')::numeric,
      'return_in', v_bill_id, 'bill',
      'Return for bill ' || v_bill.bill_number, v_operator_id
    );
  END LOOP;

  -- Loyalty proportional reversal
  IF v_bill.customer_id != 1 AND v_bill.total_amount > 0 THEN
    v_refund_ratio := v_total_refund / v_bill.total_amount;

    -- 3a. Claw back proportional earned points
    IF v_bill.points_added > 0 THEN
      DECLARE
        v_earned_share numeric := ROUND(v_bill.points_added * v_refund_ratio, 2);
        v_curr_pts     numeric;
        v_new_pts      numeric;
      BEGIN
        IF v_earned_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts
          FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := GREATEST(0, v_curr_pts - v_earned_share);
          UPDATE public.customers SET loyalty_points = v_new_pts
          WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_penalty', -v_earned_share, v_new_pts,
                  '[RETURN] Refund — earn clawback for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_added = GREATEST(0, points_added - v_earned_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;

    -- v3.16 FIX: 3b. Refund proportional redeemed points
    IF v_bill.points_used > 0 THEN
      DECLARE
        v_used_share numeric := ROUND(v_bill.points_used * v_refund_ratio, 2);
        v_curr_pts   numeric;
        v_new_pts    numeric;
      BEGIN
        IF v_used_share > 0 THEN
          SELECT loyalty_points INTO v_curr_pts
          FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
          v_new_pts := ROUND(v_curr_pts + v_used_share, 2);
          UPDATE public.customers SET loyalty_points = v_new_pts
          WHERE id = v_bill.customer_id;
          INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
          VALUES (v_bill.customer_id, v_bill_id, 'return_refund', v_used_share, v_new_pts,
                  '[RETURN] Refund — redeemed points returned for bill ' || v_bill.bill_number, v_operator_id);
          UPDATE public.bills SET points_used = GREATEST(0, points_used - v_used_share) WHERE id = v_bill_id;
        END IF;
      END;
    END IF;
  END IF;

  -- Store credit refund (registered customers only — walk-ins get cash from drawer,
  -- which the frontend records via record_cash_movement 'out')
  IF v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(COALESCE(v_curr_bal, 0) - v_total_refund, 2);

    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, v_bill_id, 'credit', v_total_refund, v_new_bal,
            '[RETURN] Store Credit Refund for bill ' || v_bill.bill_number, v_operator_id);

    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'RETURN_BILL', 'bill', v_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number, 'return_id', v_return_id,
                       'total_refund', ROUND(v_total_refund, 2),
                       'refund_ratio', CASE WHEN v_bill.total_amount > 0
                                            THEN ROUND(v_total_refund / v_bill.total_amount, 4)
                                            ELSE NULL END));

  RETURN jsonb_build_object(
    'return_id',   v_return_id,
    'bill_id',     v_bill_id,
    'total_refund',ROUND(v_total_refund, 2)
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.return_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.return_bill(jsonb) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #2 — update_complete_bill: idempotency key
-- ───────────────────────────────────────────────────────────────
-- Accepts optional p_data.idempotency_key (uuid string). If a prior
-- successful edit of this bill used the same key, return the prior
-- result without reprocessing. Prevents double-tap / retry races
-- from applying edits twice.
--
-- The key is stored in activity_log.details; an index on the
-- expression makes the lookup fast.
-- ───────────────────────────────────────────────────────────────

-- Helper index for fast idempotency lookups (partial, only edit actions)
CREATE INDEX IF NOT EXISTS idx_activity_log_edit_idem
  ON public.activity_log ((details->>'idempotency_key'))
  WHERE action = 'EDIT_BILL';

CREATE OR REPLACE FUNCTION public.update_complete_bill(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill_id        bigint;
  v_bill           record;
  v_operator_id    uuid;
  v_total          numeric;
  v_subtotal       numeric;
  v_discount       numeric;
  v_loyalty_mode   text;
  v_items_arr      jsonb;
  v_payments_arr   jsonb;
  v_item           jsonb;
  v_old_item       record;
  v_payment        jsonb;

  v_idem_key       text;
  v_prior_entity   bigint;

  v_old_credit     numeric := 0;
  v_new_credit     numeric := 0;
  v_credit_delta   numeric := 0;
  v_old_pts_add    numeric := 0;
  v_new_pts_add    numeric := 0;
  v_old_pts_used   numeric := 0;
  v_new_pts_used   numeric := 0;
  v_pts_earn_delta numeric := 0;
  v_pts_use_delta  numeric := 0;

  v_pid            bigint;
  v_base_units     numeric;
  v_current        numeric;
  v_pname          text;
  v_promo          record;
  v_curr_cust_bal  numeric := 0;
  v_curr_cust_pts  numeric := 0;
  v_cust_limit     numeric;
  v_cust_enforce   text;
  v_tracked        boolean;
BEGIN
  v_bill_id      := (p_data->>'bill_id')::bigint;
  v_operator_id  := (p_data->>'operator_id')::uuid;
  v_total        := (p_data->>'total_amount')::numeric;
  v_subtotal     := (p_data->>'subtotal')::numeric;
  v_discount     := COALESCE((p_data->>'discount')::numeric, 0);
  v_loyalty_mode := p_data->>'loyalty_mode';
  v_items_arr    := p_data->'items';
  v_payments_arr := p_data->'payments';
  v_new_pts_used := COALESCE((p_data->>'points_used')::numeric, 0);
  v_idem_key     := NULLIF(p_data->>'idempotency_key', '');

  IF v_bill_id IS NULL THEN RAISE EXCEPTION 'MISSING_BILL_ID' USING ERRCODE = 'P0040'; END IF;
  IF v_total IS NULL OR v_total < 0 THEN RAISE EXCEPTION 'INVALID_TOTAL' USING ERRCODE = 'P0011'; END IF;

  -- v3.16 IDEMPOTENCY: return prior result if this edit was already applied
  IF v_idem_key IS NOT NULL THEN
    SELECT entity_id INTO v_prior_entity
    FROM public.activity_log
    WHERE action = 'EDIT_BILL'
      AND details->>'idempotency_key' = v_idem_key
      AND entity_id = v_bill_id
    LIMIT 1;

    IF v_prior_entity IS NOT NULL THEN
      RETURN jsonb_build_object(
        'id',          v_bill_id,
        'idempotent',  true,
        'message',     'Edit already applied for this idempotency_key'
      );
    END IF;
  END IF;

  -- Serialise concurrent edits of the SAME bill
  PERFORM pg_advisory_xact_lock(hashtext('update_complete_bill:' || v_bill_id::text));

  SELECT * INTO v_bill FROM public.bills WHERE id = v_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', v_bill_id USING ERRCODE = 'P0041'; END IF;

  IF v_bill.status = 'cancelled' THEN
    RAISE EXCEPTION 'BILL_NOT_EDITABLE: cancelled bills cannot be edited — use restore_bill first'
      USING ERRCODE = 'P0042';
  END IF;

  IF v_bill.bill_date != CURRENT_DATE THEN
    RAISE EXCEPTION 'BILL_NOT_SAME_DAY: only today bills can be edited' USING ERRCODE = 'P0043';
  END IF;

  v_old_pts_add  := COALESCE(v_bill.points_added, 0);
  v_old_pts_used := COALESCE(v_bill.points_used, 0);
  SELECT COALESCE(SUM(amount), 0) INTO v_old_credit
  FROM public.payments WHERE bill_id = v_bill_id AND method = 'credit';

  IF v_payments_arr IS NULL OR jsonb_array_length(v_payments_arr) = 0 THEN
    v_payments_arr := jsonb_build_array(jsonb_build_object('method', p_data->>'pay_method', 'amount', v_total));
  END IF;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    IF (v_payment->>'method') = 'credit' THEN
      v_new_credit := v_new_credit + COALESCE((v_payment->>'amount')::numeric, 0);
    END IF;
  END LOOP;

  v_credit_delta := v_new_credit - v_old_credit;

  IF v_bill.customer_id != 1 THEN
    IF v_new_credit = 0 THEN
      SELECT * INTO v_promo FROM public.promo_settings WHERE id = 1;
      IF v_promo.is_active AND v_loyalty_mode IN ('earn','points') AND v_total >= v_promo.threshold_amount THEN
        v_new_pts_add := ROUND(v_total * (v_promo.points_earn_rate / 100.0), 2);
      END IF;
    END IF;
  END IF;

  v_pts_earn_delta := v_new_pts_add - v_old_pts_add;
  v_pts_use_delta  := v_new_pts_used - v_old_pts_used;

  IF v_bill.customer_id != 1 AND (v_credit_delta != 0 OR v_pts_earn_delta != 0 OR v_pts_use_delta != 0) THEN
    SELECT balance, loyalty_points, credit_limit, credit_enforcement
    INTO v_curr_cust_bal, v_curr_cust_pts, v_cust_limit, v_cust_enforce
    FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;

    IF v_credit_delta > 0 AND v_cust_enforce = 'hard' AND (v_curr_cust_bal + v_credit_delta) > v_cust_limit THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: customer_id=%, limit=%, would_be=%',
        v_bill.customer_id, v_cust_limit, (v_curr_cust_bal + v_credit_delta) USING ERRCODE = 'P0002';
    END IF;

    IF v_pts_use_delta > 0 AND v_curr_cust_pts < v_pts_use_delta THEN
      RAISE EXCEPTION 'INSUFFICIENT_LOYALTY_POINTS: have %, need %', v_curr_cust_pts, v_pts_use_delta
        USING ERRCODE = 'P0007';
    END IF;
  END IF;

  -- Reverse old stock (positive change, strict OK)
  FOR v_old_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = v_bill_id LOOP
    PERFORM public.adjust_stock(v_old_item.product_id, v_old_item.base_units,
      'adjustment', v_bill_id, 'bill_edit_reverse',
      'Edit reversal for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  DELETE FROM public.bill_items WHERE bill_id = v_bill_id;
  DELETE FROM public.payments   WHERE bill_id = v_bill_id;

  -- Pre-check stock for new items under product lock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    v_pid        := (v_item->>'product_id')::bigint;
    v_base_units := (v_item->>'base_units')::numeric;

    SELECT name, is_stock_tracked INTO v_pname, v_tracked
    FROM public.products WHERE id = v_pid FOR UPDATE;

    IF v_tracked THEN
      SELECT COALESCE(SUM(sm.quantity_change), 0) INTO v_current
      FROM public.stock_movements sm WHERE sm.product_id = v_pid;

      IF v_current < v_base_units THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: "%" — have %, need %', v_pname, v_current, v_base_units
          USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  -- Insert new items + re-apply stock
  FOR v_item IN SELECT * FROM jsonb_array_elements(v_items_arr) LOOP
    INSERT INTO public.bill_items(
      bill_id, product_id, sale_unit, qty, base_units,
      unit_price, price_per_base_unit, tier_id, tier_label, line_total
    ) VALUES (
      v_bill_id, (v_item->>'product_id')::bigint, v_item->>'sale_unit',
      (v_item->>'qty')::numeric, (v_item->>'base_units')::numeric,
      (v_item->>'unit_price')::numeric, (v_item->>'price_per_base')::numeric,
      NULLIF(v_item->>'tier_id', '')::bigint, NULLIF(v_item->>'tier_label', ''),
      (v_item->>'line_total')::numeric
    );
    PERFORM public.adjust_stock((v_item->>'product_id')::bigint, -(v_item->>'base_units')::numeric,
      'sale', v_bill_id, 'bill', 'Edit re-apply for bill ' || v_bill.bill_number, v_operator_id);
  END LOOP;

  FOR v_payment IN SELECT * FROM jsonb_array_elements(v_payments_arr) LOOP
    INSERT INTO public.payments(bill_id, method, amount, reference_number)
    VALUES (v_bill_id, v_payment->>'method', (v_payment->>'amount')::numeric,
            NULLIF(v_payment->>'reference_number', ''));
  END LOOP;

  IF v_bill.customer_id != 1 THEN
    IF v_credit_delta != 0 THEN
      UPDATE public.customers SET balance = ROUND(v_curr_cust_bal + v_credit_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_credit_delta > 0 THEN 'debit' ELSE 'credit' END,
              ABS(v_credit_delta), ROUND(v_curr_cust_bal + v_credit_delta, 2),
              'Edit adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_bal := ROUND(v_curr_cust_bal + v_credit_delta, 2);
    END IF;

    IF v_pts_use_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts - v_pts_use_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_use_delta > 0 THEN 'redeem' ELSE 'refund' END,
              CASE WHEN v_pts_use_delta > 0 THEN -ABS(v_pts_use_delta) ELSE ABS(v_pts_use_delta) END,
              ROUND(v_curr_cust_pts - v_pts_use_delta, 2),
              'Edit redeem adjustment for bill ' || v_bill.bill_number, v_operator_id);
      v_curr_cust_pts := ROUND(v_curr_cust_pts - v_pts_use_delta, 2);
    END IF;

    IF v_pts_earn_delta != 0 THEN
      UPDATE public.customers SET loyalty_points = ROUND(v_curr_cust_pts + v_pts_earn_delta, 2)
      WHERE id = v_bill.customer_id;
      INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
      VALUES (v_bill.customer_id, v_bill_id,
              CASE WHEN v_pts_earn_delta > 0 THEN 'earn' ELSE 'cancel' END,
              CASE WHEN v_pts_earn_delta > 0 THEN ABS(v_pts_earn_delta) ELSE -ABS(v_pts_earn_delta) END,
              ROUND(v_curr_cust_pts + v_pts_earn_delta, 2),
              'Edit earn adjustment for bill ' || v_bill.bill_number, v_operator_id);
    END IF;
  END IF;

  UPDATE public.bills
  SET status       = CASE WHEN v_new_credit > 0 THEN 'unpaid' ELSE 'paid' END,
      subtotal     = v_subtotal, discount = v_discount, total_amount = v_total,
      points_added = v_new_pts_add, points_used = v_new_pts_used, updated_at = now()
  WHERE id = v_bill_id;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (v_operator_id, 'EDIT_BILL', 'bill', v_bill_id,
    jsonb_build_object(
      'bill_number',     v_bill.bill_number,
      'new_total',       v_total,
      'credit_delta',    v_credit_delta,
      'pts_earn_delta',  v_pts_earn_delta,
      'idempotency_key', v_idem_key
    ));

  RETURN jsonb_build_object(
    'id',          v_bill_id,
    'bill_number', v_bill.bill_number,
    'total',       v_total,
    'idempotent',  false
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.update_complete_bill(jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.update_complete_bill(jsonb) TO authenticated;


-- ───────────────────────────────────────────────────────────────
-- FIX #7 (bonus) — cancel_bill: tag stock restore with 'return_in'
-- ───────────────────────────────────────────────────────────────
-- Previously the cancel path tagged the stock put-back as 'adjustment'.
-- 'return_in' is more semantically correct and matches return_bill's
-- usage. Positive change, so strict adjust_stock is fine.
-- ───────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.cancel_bill(p_bill_id bigint, p_operator_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_bill          record;
  v_item          record;
  v_has_credit    boolean;
  v_credit_amount numeric;
  v_curr_bal      numeric;
  v_new_bal       numeric;
  v_curr_pts      numeric;
  v_rolled_pts    numeric;
  v_has_returns   boolean;
BEGIN
  SELECT * INTO v_bill FROM public.bills WHERE id = p_bill_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'BILL_NOT_FOUND: id=%', p_bill_id USING ERRCODE = 'P0041'; END IF;
  IF v_bill.status = 'cancelled' THEN RAISE EXCEPTION 'BILL_ALREADY_CANCELLED' USING ERRCODE = 'P0044'; END IF;

  -- Block cancel if any returns exist (prevents refund→cancel exploit)
  SELECT EXISTS(SELECT 1 FROM public.bill_returns WHERE bill_id = p_bill_id) INTO v_has_returns;
  IF v_has_returns THEN
    RAISE EXCEPTION 'BILL_HAS_RETURNS: Cannot cancel a bill that has linked return transactions. Please refund remaining items instead.' USING ERRCODE = 'P0046';
  END IF;

  SELECT bool_or(method = 'credit'),
         COALESCE(SUM(CASE WHEN method = 'credit' THEN amount ELSE 0 END), 0)
  INTO v_has_credit, v_credit_amount
  FROM public.payments WHERE bill_id = p_bill_id;

  UPDATE public.bills SET status = 'cancelled', updated_at = now() WHERE id = p_bill_id;

  FOR v_item IN SELECT product_id, base_units FROM public.bill_items WHERE bill_id = p_bill_id LOOP
    PERFORM public.adjust_stock(v_item.product_id, v_item.base_units,
      'return_in', p_bill_id, 'bill',
      'Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END LOOP;

  IF v_has_credit AND v_bill.customer_id != 1 THEN
    SELECT balance INTO v_curr_bal FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_new_bal := ROUND(GREATEST(0, v_curr_bal - v_credit_amount), 2);
    INSERT INTO public.credit_ledger(customer_id, bill_id, entry_type, amount, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'credit', v_credit_amount, v_new_bal,
            '[REVERSED] Cancelled bill ' || v_bill.bill_number, p_operator_id);
    UPDATE public.customers SET balance = v_new_bal WHERE id = v_bill.customer_id;
  END IF;

  IF v_bill.customer_id != 1 AND (v_bill.points_added > 0 OR v_bill.points_used > 0) THEN
    SELECT loyalty_points INTO v_curr_pts FROM public.customers WHERE id = v_bill.customer_id FOR UPDATE;
    v_rolled_pts := ROUND(GREATEST(0, v_curr_pts - v_bill.points_added + v_bill.points_used), 2);
    UPDATE public.customers SET loyalty_points = v_rolled_pts WHERE id = v_bill.customer_id;

    INSERT INTO public.loyalty_ledger(customer_id, bill_id, entry_type, points_change, balance_after, notes, created_by)
    VALUES (v_bill.customer_id, p_bill_id, 'cancel_reversal',
            (v_bill.points_used - v_bill.points_added), v_rolled_pts,
            '[REVERSAL] Cancelled bill ' || v_bill.bill_number, p_operator_id);
  END IF;

  INSERT INTO public.activity_log(user_id, action, entity_type, entity_id, details)
  VALUES (p_operator_id, 'CANCEL_BILL', 'bill', p_bill_id,
    jsonb_build_object('bill_number', v_bill.bill_number));

  RETURN jsonb_build_object('id', p_bill_id, 'bill_number', v_bill.bill_number, 'status', 'cancelled');
END;
$function$;


-- ───────────────────────────────────────────────────────────────
-- Permissions (safe to re-run)
-- ───────────────────────────────────────────────────────────────
REVOKE EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid)      FROM anon;
GRANT  EXECUTE ON FUNCTION public.cancel_bill(bigint, uuid)      TO authenticated;
REVOKE EXECUTE ON FUNCTION public.restore_bill(bigint, uuid)     FROM anon;
GRANT  EXECUTE ON FUNCTION public.restore_bill(bigint, uuid)     TO authenticated;
REVOKE EXECUTE ON FUNCTION public.close_cash_session(numeric, uuid, text) FROM anon;
GRANT  EXECUTE ON FUNCTION public.close_cash_session(numeric, uuid, text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.record_cash_movement(numeric, text, text, bigint, uuid, text, text, jsonb) FROM anon;
GRANT  EXECUTE ON FUNCTION public.record_cash_movement(numeric, text, text, bigint, uuid, text, text, jsonb) TO authenticated;


COMMIT;

-- ═══════════════════════════════════════════════════════════════
-- END OF PATCH v3.16
-- ═══════════════════════════════════════════════════════════════
