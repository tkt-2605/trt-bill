// src/lib/supabase.js
// Single Supabase client instance shared across the app.
// URL and anon key come from environment variables set in .env
import { createClient } from '@supabase/supabase-js'

const url = import.meta.env.VITE_SUPABASE_URL
const key = import.meta.env.VITE_SUPABASE_ANON_KEY

if (!url || !key) {
  console.error('[supabase] VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY is missing. Copy .env.example → .env and fill in your values.')
}

export const supabase = createClient(url, key)
