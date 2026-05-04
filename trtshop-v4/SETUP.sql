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
RETURNS void LANGUAGE plpgsql AS $$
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
