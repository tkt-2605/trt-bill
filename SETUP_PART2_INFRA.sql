-- ============================================================
-- TRT ShopOS — Part 2: Indexes, Views, RLS, Triggers
-- ============================================================

-- ── INDEXES ─────────────────────────────────────────────────

-- activity_log
CREATE INDEX idx_activity_log_at ON public.activity_log USING btree (created_at DESC);
CREATE INDEX idx_activity_log_edit_idem ON public.activity_log USING btree (((details ->> 'idempotency_key'::text))) WHERE (action = 'EDIT_BILL'::text);
CREATE INDEX idx_activity_log_entity ON public.activity_log USING btree (entity_type, entity_id);
CREATE INDEX idx_activity_log_user ON public.activity_log USING btree (user_id);

-- audit_log
CREATE INDEX idx_audit_log_at ON public.audit_log USING btree (changed_at DESC);
CREATE INDEX idx_audit_log_by ON public.audit_log USING btree (changed_by) WHERE (changed_by IS NOT NULL);
CREATE INDEX idx_audit_log_table_record ON public.audit_log USING btree (table_name, record_id);

-- bill_items
CREATE INDEX idx_bill_items_bill ON public.bill_items USING btree (bill_id);
CREATE INDEX idx_bill_items_product ON public.bill_items USING btree (product_id);

-- bill_return_items
CREATE INDEX idx_bill_return_items_bill_v318 ON public.bill_return_items USING btree (return_id);

-- bills
CREATE INDEX idx_bills_created_by ON public.bills USING btree (created_by);
CREATE INDEX idx_bills_customer ON public.bills USING btree (customer_id);
CREATE INDEX idx_bills_date ON public.bills USING btree (bill_date DESC);
CREATE INDEX idx_bills_status ON public.bills USING btree (status);
CREATE UNIQUE INDEX uidx_bills_idempotency ON public.bills USING btree (idempotency_key) WHERE (idempotency_key IS NOT NULL);

-- cash_sessions
CREATE UNIQUE INDEX uq_cash_sessions_date_open ON public.cash_sessions USING btree (session_date, register_name) WHERE (status = 'open'::text);

-- credit_ledger
CREATE INDEX idx_credit_ledger_bill ON public.credit_ledger USING btree (bill_id);
CREATE INDEX idx_credit_ledger_customer ON public.credit_ledger USING btree (customer_id);

-- customer_addresses
CREATE INDEX idx_caddr_customer ON public.customer_addresses USING btree (customer_id);

-- customers
CREATE INDEX idx_customers_active ON public.customers USING btree (is_active, deleted_at);
CREATE INDEX idx_customers_email ON public.customers USING btree (email) WHERE (email IS NOT NULL);
CREATE INDEX idx_customers_phone ON public.customers USING btree (phone) WHERE (phone IS NOT NULL);

-- login_attempts
CREATE INDEX idx_login_attempts_user_time ON public.login_attempts USING btree (username, attempted_at DESC);

-- loyalty_ledger
CREATE INDEX idx_loyalty_ledger_customer ON public.loyalty_ledger USING btree (customer_id);

-- online_orders
CREATE INDEX idx_online_orders_customer ON public.online_orders USING btree (customer_id);
CREATE INDEX idx_online_orders_date ON public.online_orders USING btree (created_at DESC);
CREATE INDEX idx_online_orders_status ON public.online_orders USING btree (status);

-- payments
CREATE INDEX idx_payments_bill ON public.payments USING btree (bill_id);

-- products
CREATE INDEX idx_products_barcode_lookup ON public.products USING btree (barcode) WHERE (barcode IS NOT NULL);
CREATE INDEX idx_products_category ON public.products USING btree (category_id);
CREATE INDEX idx_products_is_active ON public.products USING btree (is_active);
CREATE INDEX idx_products_is_stock_tracked ON public.products USING btree (is_stock_tracked);
CREATE INDEX idx_products_name ON public.products USING gin (to_tsvector('english'::regconfig, name));
CREATE INDEX idx_products_return_ineligible ON public.products USING btree (return_ineligible);

-- stock_movements
CREATE INDEX idx_sm_created_at ON public.stock_movements USING btree (created_at DESC);
CREATE INDEX idx_sm_product_id ON public.stock_movements USING btree (product_id);
CREATE INDEX idx_sm_ref ON public.stock_movements USING btree (reference_id, reference_type);
CREATE INDEX idx_sm_type ON public.stock_movements USING btree (movement_type);

-- supplier_products
CREATE INDEX idx_supplier_products_product ON public.supplier_products USING btree (product_id);
CREATE INDEX idx_supplier_products_supplier ON public.supplier_products USING btree (supplier_id);


-- ── VIEWS ───────────────────────────────────────────────────

CREATE OR REPLACE VIEW public.v_inventory AS
SELECT p.id AS product_id, p.name, p.brand, p.base_unit, p.base_price,
       p.cost_price, p.barcode, p.is_active,
       COALESCE(sum(sm.quantity_change), 0) AS quantity_on_hand,
       p.updated_at AS last_updated
FROM products p LEFT JOIN stock_movements sm ON sm.product_id = p.id
WHERE p.is_active = true
GROUP BY p.id, p.name, p.brand, p.base_unit, p.base_price, p.cost_price, p.barcode, p.is_active, p.updated_at;

CREATE OR REPLACE VIEW public.v_current_stock AS
SELECT inv.product_id, inv.name, inv.brand, inv.base_unit, inv.base_price,
       inv.cost_price, inv.barcode, inv.is_active, inv.quantity_on_hand, inv.last_updated,
       COALESCE(rl.reorder_level, 0) AS reorder_level,
       CASE WHEN inv.quantity_on_hand <= 0 THEN 'out'
            WHEN inv.quantity_on_hand <= COALESCE(rl.reorder_level, 0) THEN 'low'
            ELSE 'ok' END AS stock_status
FROM v_inventory inv LEFT JOIN stock_reorder_levels rl ON rl.product_id = inv.product_id;

CREATE OR REPLACE VIEW public.v_stock_ledger AS
SELECT sm.id, sm.product_id, p.name AS product_name, p.brand, sm.movement_type,
       sm.quantity_change, sm.reference_id, sm.reference_type, sm.notes, sm.created_at,
       sum(sm.quantity_change) OVER (PARTITION BY sm.product_id ORDER BY sm.created_at, sm.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_balance
FROM stock_movements sm JOIN products p ON p.id = sm.product_id;

CREATE OR REPLACE VIEW public.v_daily_sales AS
SELECT b.bill_date, count(*) AS bill_count,
       COALESCE(sum(b.total_amount), 0) -
         COALESCE((SELECT sum(br.total_refund) FROM bill_returns br JOIN bills b2 ON b2.id = br.bill_id
                   WHERE b2.bill_date = b.bill_date AND b2.status <> 'cancelled'), 0) AS total_revenue,
       round(avg(b.total_amount), 2) AS avg_bill,
       sum(p.amount) FILTER (WHERE p.method = 'cash') AS cash,
       sum(p.amount) FILTER (WHERE p.method = 'upi') AS upi,
       sum(p.amount) FILTER (WHERE p.method = 'credit') AS credit,
       sum(p.amount) FILTER (WHERE p.method IN ('card','bank')) AS card,
       COALESCE((SELECT sum(br.total_refund) FROM bill_returns br JOIN bills b2 ON b2.id = br.bill_id
                 WHERE b2.bill_date = b.bill_date AND b2.status <> 'cancelled'), 0) AS total_returns
FROM bills b LEFT JOIN payments p ON p.bill_id = b.id
WHERE b.status <> 'cancelled'
GROUP BY b.bill_date ORDER BY b.bill_date DESC;

CREATE OR REPLACE VIEW public.v_customer_credit AS
SELECT id, name, phone, email, credit_limit, balance, credit_enforcement,
       round(balance - credit_limit, 2) AS over_limit_by
FROM customers c WHERE is_active = true AND deleted_at IS NULL AND id <> 1
ORDER BY balance DESC;

CREATE OR REPLACE VIEW public.v_supplier_balance AS
SELECT s.id, s.name, s.phone, s.contact_person,
       COALESCE(s.balance, 0) AS balance,
       count(DISTINCT po.id) FILTER (WHERE po.status = 'ordered') AS open_pos
FROM suppliers s LEFT JOIN purchase_orders po ON po.supplier_id = s.id
WHERE s.is_active = true
GROUP BY s.id, s.name, s.phone, s.contact_person, s.balance;

CREATE OR REPLACE VIEW public.v_soft_enforcement_review AS
SELECT id, name, phone, credit_limit, balance,
       round(balance - credit_limit, 2) AS over_by, credit_enforcement
FROM customers
WHERE credit_enforcement = 'soft' AND id <> 1 AND deleted_at IS NULL
ORDER BY (balance - credit_limit) DESC;


-- ── ENABLE RLS ON ALL TABLES ────────────────────────────────

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.unit_conversions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_price_tiers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_reorder_levels ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_addresses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promo_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.quotations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.quotation_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_returns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bill_return_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.online_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.online_order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.online_order_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_gateway_txns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.credit_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.loyalty_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cash_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cash_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.activity_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.login_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_registers ENABLE ROW LEVEL SECURITY;


-- ── RLS POLICIES ────────────────────────────────────────────

-- Full CRUD for anon+authenticated
CREATE POLICY profiles_crud ON public.profiles FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY categories_crud ON public.categories FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY products_crud ON public.products FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY unit_conversions_crud ON public.unit_conversions FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY product_price_tiers_crud ON public.product_price_tiers FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY stock_reorder_levels_crud ON public.stock_reorder_levels FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY customers_crud ON public.customers FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY customer_addresses_crud ON public.customer_addresses FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY suppliers_crud ON public.suppliers FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY supplier_products_crud ON public.supplier_products FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY purchase_orders_crud ON public.purchase_orders FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY purchase_order_items_crud ON public.purchase_order_items FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY promo_settings_crud ON public.promo_settings FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY quotations_crud ON public.quotations FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY quotation_items_crud ON public.quotation_items FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY cash_sessions_crud ON public.cash_sessions FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY cash_movements_crud ON public.cash_movements FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY login_attempts_crud ON public.login_attempts FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY online_orders_staff ON public.online_orders FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY online_order_items_crud ON public.online_order_items FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY online_order_events_crud ON public.online_order_events FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
CREATE POLICY payment_gateway_txns_crud ON public.payment_gateway_txns FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);

-- SELECT-only for anon+authenticated
CREATE POLICY bills_select ON public.bills FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY bill_items_select ON public.bill_items FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY bill_returns_select ON public.bill_returns FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY bill_return_items_select ON public.bill_return_items FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY payments_select ON public.payments FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY stock_movements_select ON public.stock_movements FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY credit_ledger_select ON public.credit_ledger FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY loyalty_ledger_select ON public.loyalty_ledger FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY supplier_ledger_select ON public.supplier_ledger FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY activity_log_select ON public.activity_log FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY activity_log_insert ON public.activity_log FOR INSERT TO anon, authenticated WITH CHECK (true);
CREATE POLICY audit_log_select ON public.audit_log FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY audit_log_insert ON public.audit_log FOR INSERT TO anon, authenticated WITH CHECK (true);

-- store_registers: public read, authenticated full
CREATE POLICY "Allow read access to all" ON public.store_registers FOR SELECT TO public USING (true);
CREATE POLICY "Allow all access to staff" ON public.store_registers FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);

-- online_orders: customer self-service
CREATE POLICY own_orders ON public.online_orders FOR SELECT TO public
  USING ((customer_id)::text = current_setting('app.customer_id', true));


-- ── TRIGGER FUNCTIONS ───────────────────────────────────────

CREATE OR REPLACE FUNCTION public.audit_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $fn$
DECLARE v_user uuid;
BEGIN
  BEGIN v_user := current_setting('app.current_user_id', true)::uuid;
  EXCEPTION WHEN OTHERS THEN v_user := NULL; END;
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, new_data, changed_by)
    VALUES (TG_TABLE_NAME, NEW.id::text, 'INSERT', to_jsonb(NEW), v_user); RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF to_jsonb(OLD) IS DISTINCT FROM to_jsonb(NEW) THEN
      INSERT INTO public.audit_log(table_name, record_id, action, old_data, new_data, changed_by)
      VALUES (TG_TABLE_NAME, NEW.id::text, 'UPDATE', to_jsonb(OLD), to_jsonb(NEW), v_user);
    END IF; RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    INSERT INTO public.audit_log(table_name, record_id, action, old_data, changed_by)
    VALUES (TG_TABLE_NAME, OLD.id::text, 'DELETE', to_jsonb(OLD), v_user); RETURN OLD;
  END IF; RETURN NULL;
END; $fn$;

CREATE OR REPLACE FUNCTION public.trg_activity_log_set_user() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF auth.uid() IS NOT NULL THEN NEW.user_id := auth.uid(); END IF;
  RETURN NEW;
END; $fn$;

CREATE OR REPLACE FUNCTION public.trg_audit_log_set_user() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF auth.uid() IS NOT NULL THEN NEW.changed_by := auth.uid(); END IF;
  RETURN NEW;
END; $fn$;

CREATE OR REPLACE FUNCTION public._sync_movement_at() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN NEW.movement_at := NEW.created_at; RETURN NEW; END; $fn$;

CREATE OR REPLACE FUNCTION public._sync_poi_columns() RETURNS trigger LANGUAGE plpgsql AS $fn$
BEGIN
  IF NEW.qty_ordered IS NOT NULL AND (NEW.qty IS NULL OR NEW.qty = 0) THEN NEW.qty := NEW.qty_ordered; END IF;
  IF NEW.qty IS NOT NULL THEN NEW.qty_ordered := NEW.qty; END IF;
  IF NEW.unit_cost IS NOT NULL AND (NEW.unit_price IS NULL OR NEW.unit_price = 0) THEN NEW.unit_price := NEW.unit_cost; END IF;
  IF NEW.unit_price IS NOT NULL THEN NEW.unit_cost := NEW.unit_price; END IF;
  RETURN NEW;
END; $fn$;


-- ── TRIGGERS ────────────────────────────────────────────────

CREATE TRIGGER audit_bills AFTER INSERT OR UPDATE OR DELETE ON public.bills FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_bill_items AFTER INSERT OR UPDATE OR DELETE ON public.bill_items FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_payments AFTER INSERT OR UPDATE OR DELETE ON public.payments FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_stock_movements AFTER INSERT OR UPDATE OR DELETE ON public.stock_movements FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_customers AFTER INSERT OR UPDATE OR DELETE ON public.customers FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_credit_ledger AFTER INSERT OR UPDATE OR DELETE ON public.credit_ledger FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_loyalty_ledger AFTER INSERT OR UPDATE OR DELETE ON public.loyalty_ledger FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER audit_online_orders AFTER INSERT OR UPDATE OR DELETE ON public.online_orders FOR EACH ROW EXECUTE FUNCTION audit_trigger();
CREATE TRIGGER trg_activity_log_set_user BEFORE INSERT ON public.activity_log FOR EACH ROW EXECUTE FUNCTION trg_activity_log_set_user();
CREATE TRIGGER trg_audit_log_set_user BEFORE INSERT ON public.audit_log FOR EACH ROW EXECUTE FUNCTION trg_audit_log_set_user();
CREATE TRIGGER trg_sync_movement_at BEFORE INSERT ON public.cash_movements FOR EACH ROW EXECUTE FUNCTION _sync_movement_at();
CREATE TRIGGER trg_sync_poi_columns BEFORE INSERT OR UPDATE ON public.purchase_order_items FOR EACH ROW EXECUTE FUNCTION _sync_poi_columns();
