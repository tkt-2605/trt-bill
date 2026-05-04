-- ==============================================================================
-- TRT ShopOS — Migration: Add tax_rate column + Remove barcode unique constraint
-- Run this in Supabase SQL Editor
-- ==============================================================================

BEGIN;

-- 1. Add tax_rate column (optional numeric, e.g. 5, 12, 18 for GST %)
ALTER TABLE public.products
ADD COLUMN IF NOT EXISTS tax_rate numeric DEFAULT NULL;

COMMENT ON COLUMN public.products.tax_rate IS 'GST tax rate percentage (e.g. 5, 12, 18). NULL means no tax.';

-- 2. Remove unique constraint on barcode (if it exists)
-- Try dropping common constraint names — safe even if they don't exist
DO $$
BEGIN
  -- Drop unique index if exists
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE tablename = 'products' AND indexname = 'products_barcode_key') THEN
    ALTER TABLE public.products DROP CONSTRAINT products_barcode_key;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE tablename = 'products' AND indexname = 'products_barcode_unique') THEN
    DROP INDEX public.products_barcode_unique;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE tablename = 'products' AND indexname = 'idx_products_barcode') THEN
    DROP INDEX public.idx_products_barcode;
  END IF;
  -- Generic: find and drop any unique constraint on barcode
  PERFORM 1 FROM information_schema.table_constraints tc
    JOIN information_schema.constraint_column_usage ccu ON tc.constraint_name = ccu.constraint_name
    WHERE tc.table_name = 'products' AND tc.constraint_type = 'UNIQUE' AND ccu.column_name = 'barcode';
  IF FOUND THEN
    EXECUTE format('ALTER TABLE public.products DROP CONSTRAINT %I',
      (SELECT tc.constraint_name FROM information_schema.table_constraints tc
       JOIN information_schema.constraint_column_usage ccu ON tc.constraint_name = ccu.constraint_name
       WHERE tc.table_name = 'products' AND tc.constraint_type = 'UNIQUE' AND ccu.column_name = 'barcode' LIMIT 1));
  END IF;
END $$;

-- 3. Create a regular (non-unique) index on barcode for fast lookups
CREATE INDEX IF NOT EXISTS idx_products_barcode_lookup ON public.products (barcode) WHERE barcode IS NOT NULL;

-- 4. Update the update_product_atomic RPC to handle tax_rate
CREATE OR REPLACE FUNCTION public.update_product_atomic(p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_id bigint;
  v_conv jsonb;
  v_tier jsonb;
BEGIN
  v_id := (p_data->>'id')::bigint;

  -- Update product fields
  UPDATE products SET
    name               = COALESCE(p_data->>'name', name),
    brand              = NULLIF(p_data->>'brand', ''),
    barcode            = NULLIF(p_data->>'barcode', ''),
    hsn_code           = NULLIF(p_data->>'hsn_code', ''),
    base_price         = COALESCE((p_data->>'base_price')::numeric, base_price),
    cost_price         = CASE WHEN p_data->>'cost_price' IS NOT NULL AND p_data->>'cost_price' != ''
                              THEN (p_data->>'cost_price')::numeric ELSE cost_price END,
    discount_ineligible = COALESCE((p_data->>'discount_ineligible')::boolean, discount_ineligible),
    return_ineligible  = COALESCE((p_data->>'return_ineligible')::boolean, return_ineligible),
    is_stock_tracked   = COALESCE((p_data->>'is_stock_tracked')::boolean, is_stock_tracked),
    tax_rate           = CASE WHEN p_data ? 'tax_rate' THEN
                           CASE WHEN p_data->>'tax_rate' IS NOT NULL AND p_data->>'tax_rate' != ''
                                THEN (p_data->>'tax_rate')::numeric ELSE NULL END
                         ELSE tax_rate END,
    updated_at         = now()
  WHERE id = v_id;

  -- Handle reorder level if present
  IF p_data ? 'reorder_level' THEN
    INSERT INTO stock_reorder_levels (product_id, reorder_level)
    VALUES (v_id, COALESCE((p_data->>'reorder_level')::numeric, 0))
    ON CONFLICT (product_id) DO UPDATE SET reorder_level = EXCLUDED.reorder_level;
  END IF;

  -- Replace conversions
  DELETE FROM unit_conversions WHERE product_id = v_id;
  FOR v_conv IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'conversions', '[]'::jsonb))
  LOOP
    INSERT INTO unit_conversions (product_id, sale_unit, base_unit_qty)
    VALUES (v_id, v_conv->>'sale_unit', (v_conv->>'base_unit_qty')::numeric);
  END LOOP;

  -- Replace tiers
  DELETE FROM product_price_tiers WHERE product_id = v_id;
  FOR v_tier IN SELECT * FROM jsonb_array_elements(COALESCE(p_data->'tiers', '[]'::jsonb))
  LOOP
    INSERT INTO product_price_tiers (product_id, label, min_base_qty, price_per_base_unit)
    VALUES (v_id, v_tier->>'label', (v_tier->>'min_base_qty')::numeric, (v_tier->>'price_per_base_unit')::numeric);
  END LOOP;

  RETURN jsonb_build_object('success', true, 'id', v_id);
END;
$$;

COMMIT;
