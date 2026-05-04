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
