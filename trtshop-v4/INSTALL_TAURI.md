# Building TRT ShopOS for Windows — Step by Step

## One-time setup (your development machine)

### 1. Install Rust
Open PowerShell and run:
```powershell
winget install --id Rustlang.Rustup
# Close and reopen terminal so PATH updates
rustc --version   # should print rustc 1.7x.x
```

### 2. Install Microsoft C++ Build Tools
Download from: https://visualstudio.microsoft.com/visual-cpp-build-tools/

Run the installer → select **"Desktop development with C++"** → Install.

### 3. Install Node.js (if not already)
```powershell
winget install --id OpenJS.NodeJS.LTS
```

### 4. Install project dependencies
```powershell
cd path\to\trtshop-fixed
npm install
```

---

## Build the Windows installer

```powershell
# Set your local Supabase values (baked into the build — no .env needed on shop PCs)
$env:VITE_SUPABASE_URL    = "http://192.168.1.10:54321"
$env:VITE_SUPABASE_ANON_KEY = "your-anon-key-here"

npm run tauri:build
```

First build downloads Rust crates and takes 5–15 minutes.
Subsequent builds take 1–2 minutes.

**Output files:**
```
src-tauri\target\release\bundle\
  nsis\TRT ShopOS_3.3.0_x64-setup.exe   ← use this for USB install
  msi\TRT ShopOS_3.3.0_x64_en-US.msi    ← use for Group Policy / IT deployment
```

---

## Install on the shop POS machine

1. Copy `TRT ShopOS_3.3.0_x64-setup.exe` to a USB drive
2. On the POS machine: double-click the installer
3. No admin rights needed (installs to current user)
4. A "TRT ShopOS" shortcut appears in Start Menu
5. Launch — the app opens maximised, ready for billing

WebView2 Runtime is pre-installed on:
- Windows 10 version 1803 and later ✓
- Windows 11 (all versions) ✓

If the shop machine is older (Windows 10 before 1803), WebView2 will auto-download during install.

---

## Printer setup on the shop PC

### Thermal POS receipt printer (80mm)
1. Install the printer driver from the manufacturer CD/USB
2. **Set it as the default printer** in Windows Settings → Bluetooth & devices → Printers & scanners
3. TRT ShopOS receipt print will go straight to it — no dialog

### Canon inkjet (quotations, A4)
- The print dialog will appear — select the Canon from the printer list
- Quotations use `@page { size: A4 portrait; margin: 12mm }` automatically

---

## Updating the app

Re-run `npm run tauri:build` on the development machine.
Distribute the new `.exe` to shop PCs and run it — it upgrades in place.

---

## Running in dev mode (no install required)

```powershell
cp .env.example .env
# Edit .env with your Supabase URL and anon key
npm run tauri:dev
```

Opens a native window with hot-reload. Use this for testing before building the installer.
