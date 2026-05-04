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
