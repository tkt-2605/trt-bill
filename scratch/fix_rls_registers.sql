DROP POLICY IF EXISTS "Allow all access to authenticated" ON public.store_registers;
CREATE POLICY "Allow all access to staff" ON public.store_registers FOR ALL TO anon, authenticated USING (true) WITH CHECK (true);
