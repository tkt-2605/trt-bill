-- ==============================================================================
-- TRT ShopOS PATCH v3.13 — Loyalty Points Earn Rate Fix
-- Modifies the default loyalty points earn rate to match the instant discount rate (5%).
-- ==============================================================================

UPDATE public.promo_settings 
SET points_earn_rate = 5.00 
WHERE id = 1 AND points_earn_rate = 1.00;
