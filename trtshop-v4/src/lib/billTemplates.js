// src/lib/billTemplates.js
// ─────────────────────────────────────────────────────────────
// Tax-invoice HTML builders for Regular GST Payer (intra-state CGST + SGST).
//
// buildThermalBillHtml(data)   → 80mm POS thermal receipt HTML
// buildBillOfSupplyHtml(data)  → A4 Tax Invoice HTML (kept original export
//                                name for caller compat; produces a
//                                compliant Tax Invoice now, not a Bill of
//                                Supply)
//
// Both expect each item to carry HSN, taxable_value, cgst_rate, cgst_amount,
// sgst_rate, sgst_amount (Billing.jsx fills these). Falls back to legacy
// pre-tax rendering if a line carries no tax fields.
// ─────────────────────────────────────────────────────────────
import { logoB64, signB64 } from '../assets/b64'

function esc(v) {
  return String(v ?? '')
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;')
}

function fmtMoney(n) {
  return parseFloat(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
}

function fmtDate(d) {
  return new Date(d).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' })
}

function fmtTime(d) {
  return new Date(d).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit', hour12: true })
}

// Normalise an item so renderers can rely on tax fields existing.
function normItem(i) {
  const lineTotal     = parseFloat(i.line_total || 0)
  const cgstRate      = parseFloat(i.cgst_rate ?? 0)
  const sgstRate      = parseFloat(i.sgst_rate ?? 0)
  const cgstAmount    = parseFloat(i.cgst_amount ?? 0)
  const sgstAmount    = parseFloat(i.sgst_amount ?? 0)
  const taxableValue  = parseFloat(
    i.taxable_value != null ? i.taxable_value : (lineTotal - cgstAmount - sgstAmount)
  )
  return {
    name:         i.product_name || i.products?.name || 'Item',
    brand:        i.brand || i.products?.brand || '',
    hsn:          i.hsn_code || i.products?.hsn_code || '',
    qty:          i.qty,
    saleUnit:     i.sale_unit || i.base_unit || '',
    unitPrice:    parseFloat(i.unit_price || 0),
    lineTotal,
    taxableValue: isNaN(taxableValue) ? lineTotal : taxableValue,
    cgstRate, cgstAmount, sgstRate, sgstAmount,
  }
}

// Aggregate tax totals for the receipt footer block.
function totalTaxes(items) {
  return items.reduce((acc, raw) => {
    const i = normItem(raw)
    acc.taxable += i.taxableValue
    acc.cgst    += i.cgstAmount
    acc.sgst    += i.sgstAmount
    return acc
  }, { taxable: 0, cgst: 0, sgst: 0 })
}

// ═══════════════════════════════════════════════════════════════
// THERMAL POS TAX INVOICE (80mm)
// ═══════════════════════════════════════════════════════════════
export function buildThermalBillHtml({
  billNumber, customerName, items = [], subtotal, discount, total,
  payMethod, cashGiven, changeDue, payments = [], printedAt,
  loyaltyEarned, loyaltyBalance
}) {
  const dt = printedAt || new Date().toISOString()
  const tt = totalTaxes(items)

  const itemRows = items.map(raw => {
    const i = normItem(raw)
    const taxRateLbl = (i.cgstRate + i.sgstRate).toFixed(0)
    return `<div class="iblock">
      <div class="iname">${esc(i.name)}${i.brand ? ` <span class="ibrand">· ${esc(i.brand)}</span>` : ''}</div>
      <div class="imeta">
        <span>HSN ${esc(i.hsn || '—')}</span>
        <span>${esc(i.qty)} ${esc(i.saleUnit)} @ ${fmtMoney(i.unitPrice)}</span>
      </div>
      <div class="itax">
        <span>Taxable</span><span class="v">${fmtMoney(i.taxableValue)}</span>
      </div>
      <div class="itax">
        <span>CGST ${i.cgstRate.toFixed(1)}%</span><span class="v">${fmtMoney(i.cgstAmount)}</span>
      </div>
      <div class="itax">
        <span>SGST ${i.sgstRate.toFixed(1)}%</span><span class="v">${fmtMoney(i.sgstAmount)}</span>
      </div>
      <div class="itax tot">
        <span>Total ${taxRateLbl !== '0' ? `(incl ${taxRateLbl}%)` : ''}</span>
        <span class="v">₹${fmtMoney(i.lineTotal)}</span>
      </div>
    </div>`
  }).join('')

  const payLabel = payments.length > 0
    ? payments.map(p => p.method.toUpperCase()).join(' + ')
    : (payMethod || 'CASH').toUpperCase()

  let payDetails = ''
  if (payments.length > 1) {
    payDetails = payments.map(p =>
      `<div class="kv"><span class="k">${esc(p.method.toUpperCase())}</span><span class="v">₹${fmtMoney(p.amount)}</span></div>`
    ).join('')
  } else if ((payMethod === 'cash' || payments[0]?.method === 'cash') && cashGiven > 0) {
    payDetails = `
      <div class="kv"><span class="k">Cash</span><span class="v">₹${fmtMoney(cashGiven)}</span></div>
      <div class="kv"><span class="k">Change</span><span class="v">₹${fmtMoney(changeDue)}</span></div>`
  }

  let loyaltyHtml = ''
  if (loyaltyEarned > 0 || loyaltyBalance > 0) {
    loyaltyHtml = `
    <div class="loy">
      <div class="loy-title">TRT LOYALTY POINTS</div>
      ${loyaltyEarned > 0 ? `<div class="loy-pts">${Math.round(loyaltyEarned)} <sub>pts earned</sub></div>` : ''}
      ${loyaltyBalance > 0 ? `<div class="loy-bal">Balance: <b>${Math.round(loyaltyBalance)} pts</b></div>` : ''}
      <div class="loy-note">T&amp;C apply · Management reserves right to modify</div>
    </div>`
  }

  return `<!DOCTYPE html>
<html><head><meta charset="UTF-8"><title>TRT – Tax Invoice</title>
<style>
*{margin:0;padding:0;box-sizing:border-box;}
@media print{@page{size:80mm auto;margin:0;}body{background:#fff!important;padding:0!important;}.no-print{display:none!important;}}
body{font-family:'Courier New',Courier,monospace;font-size:10px;color:#000;background:#ccc;display:flex;justify-content:center;padding:14px;}
.roll{width:80mm;background:#fff;padding:8px 8px 14px;box-shadow:0 2px 10px rgba(0,0,0,.2);}
.top{text-align:center;padding-bottom:7px;border-bottom:2px solid #000;margin-bottom:7px;}
.logo-w{width:48px;height:44px;margin:0 auto 4px;display:flex;align-items:center;justify-content:center;border:1px solid #bbb;border-radius:4px;background:#fff;overflow:hidden;padding:2px;}
.logo-w img{width:100%;height:100%;object-fit:contain;}
.sname{font-size:12px;font-weight:bold;letter-spacing:.5px;margin-bottom:2px;}
.sdet{font-size:8px;line-height:1.4;color:#333;}
.title-chip{margin:5px 0 2px;font-size:10px;font-weight:bold;background:#000;color:#fff;padding:3px 0;letter-spacing:1.5px;border-radius:3px;}
.dash{border-top:1px dashed #555;margin:5px 0;}
.solid{border-top:1.5px solid #000;margin:5px 0;}
.kv{display:flex;justify-content:space-between;font-size:8.5px;margin-bottom:2px;}
.kv .k{font-weight:bold;} .kv .v{letter-spacing:.2px;}
.iblock{padding:5px 0;border-bottom:1px dotted #999;}
.iblock:last-child{border-bottom:none;}
.iname{font-weight:bold;font-size:9.5px;margin-bottom:1px;}
.ibrand{font-weight:normal;color:#555;font-size:8.5px;}
.imeta{display:flex;justify-content:space-between;font-size:8px;color:#444;margin-bottom:2px;}
.itax{display:flex;justify-content:space-between;font-size:8.5px;}
.itax.tot{font-weight:bold;border-top:1px solid #000;margin-top:2px;padding-top:2px;}
.itax .v{font-family:'Courier New',monospace;}
.trow{display:flex;justify-content:space-between;font-size:9px;font-weight:600;margin-bottom:2px;}
.trow.grand{font-size:11.5px;font-weight:900;border-top:1.5px solid #000;padding-top:3px;margin-top:2px;}
.trow .v{font-family:'Courier New',monospace;}
.taxbox{border:1.5px solid #000;border-radius:4px;padding:5px 7px;margin:5px 0;}
.taxbox .tt{font-size:8.5px;font-weight:bold;letter-spacing:.4px;text-align:center;border-bottom:1px solid #000;padding-bottom:2px;margin-bottom:3px;}
.chip{text-align:center;font-size:8.5px;font-weight:bold;background:#000;color:#fff;padding:3px 0;border-radius:3px;margin:6px 0;letter-spacing:.5px;}
.loy{border:1.5px solid #000;border-radius:4px;padding:5px 7px;margin:6px 0;text-align:center;}
.loy-title{font-size:8.5px;font-weight:bold;letter-spacing:.4px;margin-bottom:2px;}
.loy-pts{font-size:16px;font-weight:900;letter-spacing:.5px;line-height:1.1;}
.loy-pts sub{font-size:7.5px;font-weight:600;vertical-align:baseline;}
.loy-bal{font-size:8px;margin-top:2px;}
.loy-note{font-size:7px;color:#666;font-style:italic;margin-top:3px;line-height:1.3;}
.note{font-size:7.5px;color:#444;line-height:1.55;margin-bottom:1.5px;}
.sig-row{display:flex;align-items:flex-end;justify-content:flex-end;margin:5px 0 1px;}
.sig-row img{max-width:65px;max-height:32px;object-fit:contain;}
.sig-lbl{font-size:7px;color:#555;text-align:right;border-top:1px solid #000;padding-top:2px;letter-spacing:.3px;}
.ftxt{text-align:center;font-size:9px;font-weight:bold;letter-spacing:.4px;margin:4px 0 1px;}
.fsub{text-align:center;font-size:7.5px;color:#666;font-style:italic;}
.tnc{margin-top:7px;border-top:1px dashed #888;padding-top:6px;}
.tnc-title{font-size:7.5px;font-weight:bold;text-transform:uppercase;letter-spacing:.5px;margin-bottom:3px;}
.tnc-line{font-size:6.8px;color:#555;line-height:1.45;margin-bottom:1.5px;}
</style></head>
<body><div class="roll">

  <div class="top">
    <div class="logo-w"><img src="${logoB64}" alt="TRT"></div>
    <div class="sname">TRT GENERAL STORE</div>
    <div class="sdet">PERAMBALUR – 621212 | Ph: 9047191778<br>GSTIN: 33ALNPJ1906G1ZC | State: 33 - Tamil Nadu</div>
    <div class="title-chip">TAX INVOICE</div>
  </div>

  <div class="kv"><span class="k">Bill #</span><span class="v">${esc(billNumber)}</span></div>
  <div class="kv"><span class="k">Date</span><span class="v">${fmtDate(dt)}</span></div>
  <div class="kv"><span class="k">Time</span><span class="v">${fmtTime(dt)}</span></div>
  <div class="kv"><span class="k">Customer</span><span class="v">${esc(customerName || 'Walk-in Customer')}</span></div>
  ${(loyaltyBalance !== undefined && customerName) ? `<div class="kv"><span class="k">Loyalty Points</span><span class="v">${Math.round(loyaltyBalance)}</span></div>` : ''}

  <div class="dash"></div>
  ${itemRows}
  <div class="dash"></div>

  <div class="taxbox">
    <div class="tt">TAX SUMMARY</div>
    <div class="trow"><span>Total Taxable Value</span><span class="v">₹${fmtMoney(tt.taxable)}</span></div>
    <div class="trow"><span>Total CGST</span><span class="v">₹${fmtMoney(tt.cgst)}</span></div>
    <div class="trow"><span>Total SGST</span><span class="v">₹${fmtMoney(tt.sgst)}</span></div>
    <div class="trow"><span>Total Tax</span><span class="v">₹${fmtMoney(tt.cgst + tt.sgst)}</span></div>
  </div>

  <div class="trow"><span>Sub Total</span><span class="v">₹${fmtMoney(subtotal)}</span></div>
  ${discount > 0 ? `<div class="trow"><span>Discount</span><span class="v">− ${fmtMoney(discount)}</span></div>` : ''}
  <div class="trow grand"><span>GRAND TOTAL</span><span class="v">₹${fmtMoney(total)}</span></div>

  <div class="chip">- ${esc(payLabel)} PAYMENT -</div>
  ${payDetails}

  ${loyaltyHtml}

  <div class="dash"></div>

  <div class="note">- This is a computer-generated Tax Invoice.</div>
  <div class="note">- Goods once sold are not taken back; returns subject to store policy.</div>
  <div class="note">- All disputes subject to Perambalur jurisdiction only.</div>

  <div class="sig-row"><img src="${signB64}" alt="Sig"></div>
  <div class="sig-lbl">For TRT GENERAL STORE — Authorized Signatory</div>

  <div class="solid"></div>

  <div class="ftxt">THANK YOU</div>
  <div class="fsub">Visit Again — We Value Your Business!</div>

  <div class="tnc">
    <div class="tnc-title">Terms &amp; Conditions</div>
    <div class="tnc-line">1. Loyalty Points are awarded at management's discretion and carry no cash value.</div>
    <div class="tnc-line">2. Prices are inclusive of CGST + SGST as shown above.</div>
    <div class="tnc-line">3. Returns must be presented with original Tax Invoice within store-policy period.</div>
    <div class="tnc-line">4. Management reserves the right to refuse or modify any transaction.</div>
  </div>

</div></body></html>`
}

// ═══════════════════════════════════════════════════════════════
// A4 TAX INVOICE  (replaces the old Bill-of-Supply layout)
// Export name preserved: buildBillOfSupplyHtml — callers unchanged.
// ═══════════════════════════════════════════════════════════════
export function buildBillOfSupplyHtml({
  billNumber, customerName, customerPhone, items = [],
  subtotal, discount, total, printedAt, payments = [], payMethod
}) {
  const dt = printedAt || new Date().toISOString()
  const tt = totalTaxes(items)

  const itemRows = items.map((raw, idx) => {
    const i = normItem(raw)
    return `<tr>
      <td class="c" style="color:#94a3b8;font-size:11px;font-weight:600">${idx + 1}</td>
      <td>
        <div class="iname">${esc(i.name)}</div>
        ${i.brand ? `<div class="ibrand">${esc(i.brand)}</div>` : ''}
      </td>
      <td class="c mono">${esc(i.hsn || '—')}</td>
      <td class="c">${esc(i.qty)} ${esc(i.saleUnit)}</td>
      <td class="r mono">${fmtMoney(i.taxableValue)}</td>
      <td class="c mono" style="color:#555">${i.cgstRate.toFixed(1)}%</td>
      <td class="r mono">${fmtMoney(i.cgstAmount)}</td>
      <td class="c mono" style="color:#555">${i.sgstRate.toFixed(1)}%</td>
      <td class="r mono">${fmtMoney(i.sgstAmount)}</td>
      <td class="r mono" style="font-weight:900">${fmtMoney(i.lineTotal)}</td>
    </tr>`
  }).join('')

  const payLabel = payments.length > 0
    ? payments.map(p => `${p.method.toUpperCase()}: ₹${fmtMoney(p.amount)}`).join(' | ')
    : `${(payMethod || 'CASH').toUpperCase()}: ₹${fmtMoney(total)}`

  return `<!DOCTYPE html>
<html><head><meta charset="UTF-8"><title>TRT General Store – Tax Invoice</title>
<style>
*{margin:0;padding:0;box-sizing:border-box;}
@media print{
  @page{size:A4;margin:0;}
  body{background:#fff!important;padding:0!important;}
  .page{box-shadow:none!important;max-width:none!important;min-height:auto!important;}
  .no-print{display:none!important;}
}
html,body{height:100%;}
body{font-family:'Segoe UI',Tahoma,Geneva,Verdana,sans-serif;color:#1a1a1a;background:#e9ecef;display:flex;justify-content:center;padding:20px;}
.mono{font-family:'Courier New',monospace;}
.page{
  background:#fff;width:210mm;min-height:297mm;
  padding:18mm 16mm 14mm 16mm;
  box-shadow:0 4px 28px rgba(0,0,0,.13);
  display:flex;flex-direction:column;
}

.hdr{display:flex;align-items:flex-start;justify-content:space-between;gap:16px;border-bottom:3.5px solid #1e3a8a;padding-bottom:20px;margin-bottom:24px;}
.hdr-left{display:flex;align-items:center;gap:16px;flex:1;}
.logo-box{width:78px;height:78px;flex-shrink:0;display:flex;align-items:center;justify-content:center;background:#fff;border:2px solid #d0d9ea;border-radius:10px;padding:5px;overflow:hidden;}
.logo-box img{width:100%;height:100%;object-fit:contain;}
.co-name{font-size:23px;font-weight:900;color:#1e3a8a;letter-spacing:.5px;margin-bottom:6px;}
.co-det{font-size:11px;color:#444;line-height:1.7;font-weight:600;}
.hdr-right{flex-shrink:0;text-align:right;}
.doc-title{font-size:24px;font-weight:900;color:#1e3a8a;text-transform:uppercase;letter-spacing:2px;line-height:1;margin-right:5px;}
.doc-sub{margin-top:5px;display:inline-block;font-size:9.5px;font-weight:700;color:#1e3a8a;background:#eef2ff;border:1px solid #c7d2fe;padding:3px 10px;border-radius:20px;letter-spacing:.5px;}

.meta-row{display:flex;justify-content:space-between;gap:24px;margin-bottom:20px;align-items:flex-start;}
.bill-to{flex:1;}
.bill-to-lbl{font-size:9px;font-weight:700;color:#999;text-transform:uppercase;letter-spacing:.8px;margin-bottom:4px;}
.bill-to-name{font-size:15px;font-weight:700;color:#111;margin-bottom:2px;}
.bill-to-line{font-size:11.5px;color:#666;font-weight:500;line-height:1.6;}
.meta-card{flex-shrink:0;display:grid;grid-template-columns:auto auto;gap:4px 16px;font-size:11.5px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:8px;padding:10px 14px;align-self:flex-start;}
.meta-card b{color:#1e3a8a;font-weight:700;}
.meta-card span{color:#444;}

.tbl-section{flex:1;}
.sec-lbl{font-size:10px;font-weight:700;color:#1e3a8a;text-transform:uppercase;letter-spacing:.8px;margin-bottom:8px;border-bottom:1px solid #e2e8f0;padding-bottom:5px;}
table{width:100%;border-collapse:collapse;font-size:11.5px;margin-bottom:18px;}
thead tr{background:#1e3a8a;color:#fff;}
thead th{padding:9px 8px;text-align:left;font-size:9.5px;font-weight:700;text-transform:uppercase;letter-spacing:.4px;}
tbody tr{border-bottom:1px solid #eef1f6;}
tbody tr:nth-child(even){background:#fafbfd;}
tbody tr:last-child{border-bottom:1.5px solid #dde3ee;}
td{padding:9px 8px;vertical-align:middle;} td.c{text-align:center;} td.r{text-align:right;}
.iname{font-size:12.5px;font-weight:700;color:#1a1a1a;}
.ibrand{font-size:10px;color:#888;font-weight:500;margin-top:2px;}

.tot-wrap{display:flex;justify-content:space-between;gap:18px;margin-bottom:24px;}
.tax-box{flex:1;border:1px solid #e2e8f0;border-radius:10px;overflow:hidden;}
.tax-box .h{background:#f1f5f9;padding:8px 14px;font-size:11px;font-weight:800;color:#1e3a8a;text-transform:uppercase;letter-spacing:.6px;border-bottom:1px solid #e2e8f0;}
.tax-box .row{display:flex;justify-content:space-between;padding:7px 14px;font-size:12.5px;font-weight:600;border-bottom:1px solid #f1f5f9;color:#555;}
.tax-box .row span:last-child{font-family:'Courier New',monospace;font-weight:800;color:#111;}
.tax-box .row.grand{background:#1e3a8a;color:#fff;font-size:13.5px;}
.tax-box .row.grand span:last-child{color:#fff;}
.tot-box{width:300px;border:1px solid #e2e8f0;border-radius:10px;overflow:hidden;}
.tr{display:flex;justify-content:space-between;padding:9px 16px;font-size:13px;font-weight:600;border-bottom:1px solid #e8edf5;color:#555;}
.tr span:last-child{font-family:'Courier New',monospace;font-weight:700;color:#111;}
.tr-grand{display:flex;justify-content:space-between;padding:13px 16px;font-size:16px;font-weight:800;background:#f1f5f9;color:#000;}
.tr-grand span:last-child{font-family:'Courier New',monospace;}

.footer-row{display:flex;justify-content:space-between;align-items:flex-end;border-top:3px solid #1e3a8a;padding-top:20px;margin-top:auto;gap:24px;}
.pay-box{background:#f8fafc;border:1.5px solid #dde6f0;border-radius:12px;padding:16px 18px;font-size:11.5px;flex:1;}
.pay-title{font-weight:900;font-size:11px;color:#1e3a8a;text-transform:uppercase;letter-spacing:.6px;border-bottom:1.5px solid #dde6f0;padding-bottom:6px;margin-bottom:8px;}
.pay-line{color:#334155;font-weight:600;line-height:1.9;}
.sig-col{flex-shrink:0;width:230px;text-align:right;}
.sig-for{font-size:13.5px;font-weight:800;color:#1e3a8a;margin-bottom:8px;}
.sig-img{height:60px;display:flex;align-items:flex-end;justify-content:flex-end;margin-bottom:6px;}
.sig-img img{max-width:150px;max-height:60px;object-fit:contain;}
.sig-line{border-top:2.5px solid #1e3a8a;padding-top:8px;font-size:10.5px;font-weight:900;letter-spacing:1.2px;color:#1e3a8a;text-transform:uppercase;}

.bottom-bar{display:flex;justify-content:space-between;align-items:center;margin-top:18px;padding-top:14px;border-top:1.5px dashed #c4cdd8;}
.thank{font-size:12px;color:#555;font-weight:700;font-style:italic;}
.legal{font-size:9px;color:#888;font-weight:600;max-width:480px;text-align:right;line-height:1.6;}
</style></head>
<body><div class="page">

  <div class="hdr">
    <div class="hdr-left">
      <div class="logo-box"><img src="${logoB64}" alt="TRT"></div>
      <div>
        <div class="co-name">TRT GENERAL STORE</div>
        <div class="co-det">
          (TRT HOTSPOT) 21/B1, VENKATESAPURAM, PERAMBALUR – 621212<br>
          Ph: 9047191778 | Email: trtgeneralstoreperambalur@gmail.com<br>
          <strong>GSTIN: 33ALNPJ1906G1ZC</strong> &nbsp;·&nbsp; <strong>State: 33 — Tamil Nadu</strong>
        </div>
      </div>
    </div>
    <div class="hdr-right">
      <div class="doc-title">Tax Invoice</div>
    </div>
  </div>

  <div class="meta-row">
    <div class="bill-to">
      <div class="bill-to-lbl">Billed To</div>
      <div class="bill-to-name">${esc(customerName || 'Walk-in Customer')}</div>
      <div class="bill-to-line">
        ${customerPhone ? `Ph: ${esc(customerPhone)} · ` : ''}Place of Supply: 33 — Tamil Nadu
      </div>
    </div>
    <div class="meta-card">
      <span>Invoice No.</span><b>${esc(billNumber)}</b>
      <span>Invoice Date</span><b>${fmtDate(dt)}</b>
      <span>Payment</span><b>${esc(payLabel)}</b>
    </div>
  </div>

  <div class="tbl-section">
    <div class="sec-lbl">Items</div>
    <table>
      <thead><tr>
        <th class="c" style="width:3%">#</th>
        <th style="width:24%">Description</th>
        <th class="c" style="width:8%">HSN</th>
        <th class="c" style="width:8%">Qty</th>
        <th class="r" style="width:11%">Taxable&nbsp;(₹)</th>
        <th class="c" style="width:6%">CGST %</th>
        <th class="r" style="width:9%">CGST&nbsp;(₹)</th>
        <th class="c" style="width:6%">SGST %</th>
        <th class="r" style="width:9%">SGST&nbsp;(₹)</th>
        <th class="r" style="width:11%">Total&nbsp;(₹)</th>
      </tr></thead>
      <tbody>${itemRows}</tbody>
    </table>

    <div class="tot-wrap">
      <div class="tax-box">
        <div class="h">Tax Summary (Intra-state)</div>
        <div class="row"><span>Total Taxable Value</span><span>₹ ${fmtMoney(tt.taxable)}</span></div>
        <div class="row"><span>Total CGST</span><span>₹ ${fmtMoney(tt.cgst)}</span></div>
        <div class="row"><span>Total SGST</span><span>₹ ${fmtMoney(tt.sgst)}</span></div>
        <div class="row grand"><span>TOTAL TAX</span><span>₹ ${fmtMoney(tt.cgst + tt.sgst)}</span></div>
      </div>
      <div class="tot-box">
        <div class="tr"><span>Sub Total</span><span>₹ ${fmtMoney(subtotal)}</span></div>
        <div class="tr"><span>Discount</span><span>− ₹ ${fmtMoney(discount || 0)}</span></div>
        <div class="tr-grand"><span>GRAND TOTAL</span><span>₹ ${fmtMoney(total)}</span></div>
      </div>
    </div>
  </div>

  <div class="footer-row">
    <div class="pay-box">
      <div class="pay-title">Payment Details</div>
      <div class="pay-line">
        <b>Account Name :</b> T.R.T. GENERAL STORE<br>
        <b>Account No &nbsp;&nbsp;:</b> 0800073000000013<br>
        <b>IFSC Code &nbsp;&nbsp;&nbsp;:</b> SIBL0000800<br>
        <b>Bank &nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;:</b> South Indian Bank, PERAMBALUR
      </div>
    </div>
    <div class="sig-col">
      <div class="sig-for">For, TRT GENERAL STORE</div>
      <div class="sig-img"><img src="${signB64}" alt="Signature"></div>
      <div class="sig-line">Authorized Signatory</div>
    </div>
  </div>

  <div class="bottom-bar">
    <div class="thank">Thank you for your business!</div>
    <div class="legal">
      This is a Tax Invoice issued under Sec 31 of the CGST Act, 2017. CGST + SGST applied as the place of supply
      (33 — Tamil Nadu) matches the supplier's state. Subject to Perambalur jurisdiction.
    </div>
  </div>

</div></body></html>`
}
