import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

// https://vitejs.dev/config/
export default defineConfig(({command}) => ({
  plugins: [react()],

  // Tauri expects a fixed port in dev mode
  server: {
    port:         1420,
    strictPort:   true,
    // Allow Tauri's webview to reach the dev server
    host:         '127.0.0.1',
  },

  // Vite's env prefix — expose VITE_* to the app
  envPrefix: ['VITE_'],

  build: {
    // Tauri supports es2021
    target:           process.env.TAURI_ENV_PLATFORM === 'windows'
                        ? 'chrome105'
                        : 'safari13',
    // Don't minify for debugging in dev; Tauri release build does it
    minify:           !process.env.TAURI_ENV_DEBUG ? 'esbuild' : false,
    sourcemap:        !!process.env.TAURI_ENV_DEBUG,
  },
}))
