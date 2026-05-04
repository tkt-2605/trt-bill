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
