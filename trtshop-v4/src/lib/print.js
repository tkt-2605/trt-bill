// src/lib/print.js
// ─────────────────────────────────────────────────────────────
// Unified print bridge.
//
// Tauri desktop  → calls `print_document` Rust command.
//   Rust writes a temp HTML file, opens a hidden WebviewWindow,
//   which calls window.print() on load, then window.close().
//   No popup visible to the cashier — OS print dialog appears.
//
// Browser fallback → hidden <iframe> (thermal) or window.open (A4).
//
// Usage:
//   import { printThermal, printInkjet } from '../lib/print'
//   await printThermal(htmlBodyString)   // 80mm POS receipt
//   await printInkjet(htmlBodyString)    // A4 Canon inkjet
// ─────────────────────────────────────────────────────────────

const isTauri = typeof window !== 'undefined' &&
  typeof window.__TAURI_INTERNALS__ !== 'undefined'

// ── Tauri path ────────────────────────────────────────────────

async function tauriPrint(html, printerType) {
  // @tauri-apps/api/core is the stable Tauri 2 import path
  const { invoke } = await import('@tauri-apps/api/core')
  await invoke('print_document', { html, printerType })
}

// ── Browser fallback paths ────────────────────────────────────

function browserThermal(html) {
  return new Promise((resolve) => {
    const frame = document.createElement('iframe')
    Object.assign(frame.style, {
      position: 'fixed', right: '0', bottom: '0',
      width: '0', height: '0', border: '0',
    })
    document.body.appendChild(frame)
    const doc = frame.contentWindow?.document
    if (!doc) { frame.remove(); resolve(); return }
    doc.open()
    doc.write(wrapHtml(html, 'thermal'))
    doc.close()
    setTimeout(() => {
      try { frame.contentWindow?.focus(); frame.contentWindow?.print() }
      finally { setTimeout(() => frame.remove(), 1400) }
      resolve()
    }, 220)
  })
}

function browserInkjet(html) {
  return new Promise((resolve) => {
    const w = window.open('', '_blank', 'width=820,height=1050')
    if (!w) {
      // popup blocked — fall back to iframe
      const frame = document.createElement('iframe')
      Object.assign(frame.style, {
        position: 'fixed', right: '0', bottom: '0',
        width: '0', height: '0', border: '0',
      })
      document.body.appendChild(frame)
      const doc = frame.contentWindow?.document
      if (!doc) { frame.remove(); resolve(); return }
      doc.open()
      doc.write(wrapHtml(html, 'inkjet'))
      doc.close()
      setTimeout(() => {
        try { frame.contentWindow?.focus(); frame.contentWindow?.print() }
        finally { setTimeout(() => frame.remove(), 1400) }
        resolve()
      }, 220)
      return
    }
    w.document.open()
    w.document.write(wrapHtml(html, 'inkjet'))
    w.document.close()
    setTimeout(() => {
      try {
        w.onafterprint = () => { try { w.close() } catch (_) {} }
        w.focus(); w.print()
      } catch (_) {}
      resolve()
    }, 160)
  })
}

function wrapHtml(body, type) {
  const css = type === 'thermal'
    ? `@page{size:80mm auto;margin:2mm}body{margin:0;font-family:'Courier New',monospace;font-size:11px}`
    : `@page{size:A4 portrait;margin:12mm}body{margin:0;font-family:Arial,sans-serif;font-size:11pt;color:#111}`
  return `<!doctype html><html><head><meta charset="utf-8"><style>${css}</style></head><body>${body}</body></html>`
}

// ── Public API ────────────────────────────────────────────────

/**
 * Print to 80mm thermal / POS receipt printer.
 * @param {string} html - Body HTML only (no html/head/body wrapper).
 */
export async function printThermal(html) {
  if (isTauri) {
    await tauriPrint(html, 'thermal')
  } else {
    await browserThermal(html)
  }
}

/**
 * Print to A4 inkjet (quotations, reports).
 * @param {string} html - Body HTML only (no html/head/body wrapper).
 */
export async function printInkjet(html) {
  if (isTauri) {
    await tauriPrint(html, 'inkjet')
  } else {
    await browserInkjet(html)
  }
}

/**
 * Print ESC/POS receipt to the Win32 print spooler.
 * Prepends the embedded logo bitmap then sends as raw bytes.
 * @param {string} rawText - ESC/POS string from buildRawReceipt()
 */
export async function printThermalRaw(rawText, printerName = null) {
  if (isTauri) {
    const { invoke } = await import('@tauri-apps/api/core')
    const { LOGO_ESCPOS } = await import('./logoEscPos')
    const textBytes = new TextEncoder().encode(rawText)
    const combined  = new Uint8Array(LOGO_ESCPOS.length + textBytes.length)
    combined.set(LOGO_ESCPOS, 0)
    combined.set(textBytes, LOGO_ESCPOS.length)
    await invoke('print_raw_bytes', { bytes: Array.from(combined), printerName })
  } else {
    console.warn('Raw spooler printing only works in Tauri Windows.')
  }
}
