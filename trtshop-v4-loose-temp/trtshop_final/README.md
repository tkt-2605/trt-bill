# TRT ShopOS v3.5

React + Supabase POS — packaged as a Windows desktop app via Tauri 2.

---

## What changed in v3.3

| # | Fix | Where |
|---|-----|-------|
| FIX-01 | `create_complete_bill` now stores one `payments` row per split-payment method | `PATCH_v3_3.sql` |
| FIX-02 | `cancel_bill` no longer crashes on split-payment bills | `PATCH_v3_3.sql` |
| FIX-03 | `restore_bill` no longer crashes on split-payment bills | `PATCH_v3_3.sql` |
| FIX-04 | `return_bill` no longer crashes on split-payment bills; cash refund pro-rated | `PATCH_v3_3.sql` |
| FIX-05 | `reverse_purchase_order` — new atomic RPC, replaces multi-step JS | `PATCH_v3_3.sql` |
| FIX-06 | `processReturn()` now logs cash-out to cash counter | `Bills.jsx` |
| FIX-07 | `reversePO()` delegates to new atomic RPC | `Other.jsx` |
| FIX-08 | `.env` with real credentials removed from repo | Root |
| FEAT-01 | Tauri 2 desktop packaging — Windows installer (NSIS + MSI) | `src-tauri/` |
| FEAT-02 | Native print bridge — no browser popup for receipts or quotations | `src/lib/print.js` |

---

## Prerequisites

### Development machine (build once, deploy anywhere)
- [Node.js](https://nodejs.org/) 18 or later
- [Rust](https://www.rust-lang.org/tools/install) (stable) — `rustup install stable`
- [Tauri prerequisites for Windows](https://tauri.app/start/prerequisites/#windows):
  - Microsoft C++ Build Tools **or** Visual Studio 2022 with "Desktop development with C++"
  - WebView2 Runtime (already installed on Windows 10 1803+ and Windows 11)

Install Rust on Windows:
```powershell
winget install --id Rustlang.Rustup
```

Install Node deps:
```bash
npm install
```

---

## Database setup (run in order on a fresh project)

```sql
-- In Supabase SQL editor, run each file in sequence:
1. SETUP.sql
2. PATCH_v3_1.sql
3. PATCH_v3_2.sql
4. PATCH_v3_3.sql
5. PATCH_v3_4.sql       ← B-01–B-04: loyalty-on-credit guard, cancel/restore loyalty ledger, return loyalty
6. PATCH_v3_5.sql       ← B-05–B-09: credit bill status='unpaid', delta edits, RLS hardening
7. PATCH_v3_6.sql       ← N-01 thru N-06: restore status fix, credit portion fix, double-return guard
```

After running: **Settings → API → Reload Schema**

> **PATCH_v3_7** adds loose item barcode support. Scan `L120` to add ₹120 loose item instantly.

### First login
The admin password is printed **once** to the SQL editor output as a `NOTICE` line when `SETUP.sql` runs. Copy it immediately. Change it via Users page after first login.

---

## Running locally (web dev mode)

```bash
cp .env.example .env
# fill in VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY
npm run dev
# open http://localhost:1420
```

---

## Running as Tauri desktop app (dev mode)

```bash
cp .env.example .env
# fill in your values
npm run tauri:dev
```

This starts Vite on port 1420 and opens a native window wrapping it. Hot-reload works exactly like browser dev mode.

---

## Building the Windows installer

```bash
npm run tauri:build
```

Outputs to `src-tauri/target/release/bundle/`:
- `nsis/TRT ShopOS_3.3.0_x64-setup.exe` — single-file installer (recommended for USB install)
- `msi/TRT ShopOS_3.3.0_x64_en-US.msi` — MSI for enterprise deployment / Group Policy

The installer:
- Installs to `%LOCALAPPDATA%\TRT ShopOS` (current user, no admin rights needed)
- Creates a Start Menu shortcut
- Bundles the app + WebView2 bootstrapper
- Self-contained: no Node, no npm, no Rust needed on the shop PC

---

## Printing architecture

| Scenario | Receipt (thermal 80mm) | Quotation / report (A4) |
|---|---|---|
| Tauri desktop | `print_document` Rust command → hidden webview → `window.print()` → auto-close | Same, `@page { size: A4 }` |
| Browser (fallback) | Hidden `<iframe>` | `window.open()` popup |

All print calls go through `src/lib/print.js`:
```js
import { printThermal, printInkjet } from '../lib/print'

// In your component:
await printThermal(htmlBodyString)   // bills — 80mm roll
await printInkjet(htmlBodyString)    // quotations — Canon inkjet A4
```

**Printer setup on the shop PC:**
- Set the thermal POS printer as the **default printer** in Windows Settings
- For quotations, the print dialog lets the cashier pick the Canon inkjet manually

If you want to lock quotations to always print to the Canon without a dialog, set the Canon as default and handle receipts with "Print to specific printer" via the Windows default printer toggle — or use a future `printer_name` parameter in the Rust command.

---

## Deployment to shop PC

1. Copy `TRT ShopOS_3.3.0_x64-setup.exe` to a USB drive
2. Run on the shop PC — no admin rights required
3. Create `.env` equivalent: the app reads from `%APPDATA%\trt-shopos\.env` if it exists, otherwise uses the values baked in at build time

**Recommended: bake the Supabase URL and anon key into the build** (they are not secrets — anon key is public by design, RLS + RPCs protect the data):
```bash
VITE_SUPABASE_URL=http://192.168.1.10:54321 \
VITE_SUPABASE_ANON_KEY=your-local-anon-key \
npm run tauri:build
```

This produces a shop-ready installer with no `.env` file needed on the POS machines.

---

## Role access matrix

| Page | Admin | Cashier | Stock Manager |
|------|-------|---------|---------------|
| Dashboard | ✅ | — | — |
| Billing | ✅ | ✅ | — |
| Bills | ✅ | ✅ | — |
| Returns History | ✅ | ✅ | — |
| Quotations | ✅ | ✅ | — |
| Inventory | ✅ | ✅ | ✅ |
| Purchasing | ✅ | — | ✅ |
| Suppliers | ✅ | — | ✅ |
| Customers | ✅ | ✅ | — |
| Credit | ✅ | — | — |
| Cash Counter | ✅ | ✅ | — |
| Reports | ✅ | — | — |
| Activity Log | ✅ | — | — |
| Users | ✅ | — | — |

---

## Project structure

```
src/
  App.jsx                  — Routes + layout
  main.jsx                 — Entry point + ErrorBoundary
  index.css                — CSS variables (theme)
  lib/
    supabase.js            — Supabase client (singleton)
    print.js               — Unified print bridge (Tauri + browser)
  store/
    authStore.js           — Zustand session store (sessionStorage)
  context/
    BillingContext.jsx     — Multi-tab billing state
  components/
    UI.jsx                 — Shared: Card, Btn, Input, Select, Modal, Table…
    Sidebar.jsx            — Navigation + user info
    ProtectedRoute.jsx     — Role-based route guard
  pages/
    Login.jsx              — Staff login
    Users.jsx              — Staff management
    Billing.jsx            — POS billing with multi-tab + split payment support
    Bills.jsx              — Bill history, cancel, restore, return
    Other.jsx              — Inventory, Purchasing, Customers, Credit, Suppliers, Reports
    Dashboard.jsx          — KPI overview
    CashCounter.jsx        — Cash session management
    Quotations.jsx         — Quotation creation and A4 print

src-tauri/
  Cargo.toml               — Rust dependencies
  build.rs                 — Tauri build script
  tauri.conf.json          — Window, bundle, CSP config
  src/
    main.rs                — Entry point (just calls lib::run)
    lib.rs                 — print_document + close_print_window commands

SQL patches (apply in order):
  SETUP.sql                — Full schema, RLS, seed data
  PATCH_v3_1.sql           — Security RPCs (admin checks, brute force, atomic bills)
  PATCH_v3_2.sql           — Atomic ledger RPCs (credit, supplier, PO receive)
  PATCH_v3_3.sql           — Split payment fix + reverse_purchase_order
  PATCH_v3_4.sql           — B-01–B-04: loyalty-on-credit, cancel/restore/return ledger entries
  PATCH_v3_5.sql           — B-05–B-09: unpaid credit bills, delta edits, RLS hardening
  PATCH_v3_6.sql           — N-02–N-06: restore status, credit portion, double-return guard, pro-rate loyalty
```

---

## Upgrading from v3.2

```sql
-- Run in Supabase SQL editor in sequence:
-- PATCH_v3_4.sql → PATCH_v3_5.sql → PATCH_v3_6.sql
```

No frontend migration needed beyond deploying the new build.
