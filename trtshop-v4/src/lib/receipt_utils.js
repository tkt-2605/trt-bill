// src/lib/receipt_utils.js — ESC/POS receipt for TVS RP 3200 Star (80mm, Font A = 42 chars)

const ESC = '\x1B', GS = '\x1D'
const INIT         = `${ESC}@`
const LF           = '\n'
const ALIGN_LEFT   = `${ESC}a\x00`
const ALIGN_CENTER = `${ESC}a\x01`
const ALIGN_RIGHT  = `${ESC}a\x02`
const BOLD_ON      = `${ESC}E\x01`
const BOLD_OFF     = `${ESC}E\x00`
const MODE_NORMAL  = `${ESC}!\x00`   // Font A normal
const MODE_DWHB    = `${ESC}!\x38`   // Font A double-width + double-height + bold
const MODE_DH_B    = `${ESC}!\x18`   // Font A double-height + bold
const MODE_FONTB   = `${ESC}!\x01`   // Font B condensed (T&C only)
const FEED_N = n   => `${ESC}d${String.fromCharCode(n)}`
const CUT          = `${GS}V\x01`

// ── Layout (42 chars, Font A) ────────────────────────────────────
// 2-line item format:
//   Line 1: sno(2) sp name(up to 39 chars)
//   Line 2: indent(3) + qty(13) + rate(13) + amt(13) = 42
const C = { SNO: 2, COL: 13 }   // COL = (42-3)/3 = 13 per number column
const INDENT = C.SNO + 1
const W = 42

function rule(ch = '-') { return ch.repeat(W) + LF }
function kv(l, r) {
  const gap = Math.max(1, W - String(l).length - String(r).length)
  return String(l) + ' '.repeat(gap) + String(r) + LF
}
function trunc(s, n) { return String(s || '').slice(0, n) }
function fmtM(n) {
  return parseFloat(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
}
function fmtDate(d) { return new Date(d).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' }) }
function fmtTime(d) { return new Date(d).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit', hour12: true }) }

// 2-line item: name on line 1, numbers evenly spaced on line 2, tax line if applicable
function itemRow(idx, item) {
  const sno   = String(idx + 1).padStart(C.SNO)
  const name  = String(item.product_name || item.products?.name || 'Item').slice(0, W - INDENT)
  const qtyN  = String(parseFloat(item.qty) % 1 === 0 ? parseInt(item.qty) : parseFloat(item.qty).toFixed(1))
  const unit  = String(item.sale_unit || 'pc').slice(0, Math.max(1, C.COL - qtyN.length))
  const qty   = (qtyN + unit).padStart(C.COL)
  const rate  = fmtM(item.unit_price).padStart(C.COL)
  const amt   = fmtM(item.line_total).padStart(C.COL)
  const line1 = `${sno} ${name}`
  const line2 = `${' '.repeat(INDENT)}${qty}${rate}${amt}`
  
  let result = `${line1}${LF}${line2}${LF}`
  
  // Add tax line if item has CGST or SGST
  const cgst = parseFloat(item.cgst_amount || 0)
  const sgst = parseFloat(item.sgst_amount || 0)
  const totalTax = cgst + sgst
  
  if (totalTax > 0) {
    const taxRate = parseFloat(item.cgst_rate || 0)
    const taxLine = `${' '.repeat(INDENT)}Tax: ${fmtM(totalTax)} (${taxRate}%)${LF}`
    result += taxLine
  }
  
  return result
}

export function buildRawReceipt({
  billNumber, customerName, items = [],
  total, discount, subtotal,
  payMethod, cashGiven, changeDue,
  payments = [], printedAt,
  loyaltyEarned, loyaltyBalance,
}) {
  const dt  = printedAt || new Date().toISOString()
  const out = []
  const p   = (...s) => out.push(...s)
  const pl  = (...s) => { out.push(...s, LF) }

  p(INIT)

  // ── HEADER ────────────────────────────────────────────────────
  // Logo is prepended as ESC/POS bitmap by print.js before sending to spooler
  p(ALIGN_CENTER, MODE_DWHB)
  pl('TRT GENERAL STORE')
  p(MODE_NORMAL)
  pl('PERAMBALUR - 621212')
  pl('Ph: 9047191778  GSTIN: 33ALNPJ1906G1ZC')
  p(ALIGN_CENTER)
  p(rule('='))
  p(BOLD_ON)
  pl('CASH BILL')
  p(BOLD_OFF)
  p(rule('-'))

  // ── BILL META ─────────────────────────────────────────────────
  p(ALIGN_LEFT)
  p(kv(`Bill # : ${trunc(billNumber, 18)}`, fmtDate(dt)))
  p(kv(`Time   : ${fmtTime(dt)}`, ''))
  p(`Cust   : ${trunc(customerName || 'Walk-in Customer', 30)}${LF}`)
  const loyPts = loyaltyBalance != null ? Math.round(loyaltyBalance) : 0
  p(kv('Loyalty', `${loyPts} pts`))
  p(rule('-'))

  // ── ITEMS TABLE ───────────────────────────────────────────────
  p(ALIGN_LEFT, BOLD_ON)
  pl(`${'#'.padStart(C.SNO)} ITEM NAME`)
  pl(`${' '.repeat(INDENT)}${'QTY'.padStart(C.COL)}${'RATE'.padStart(C.COL)}${'AMT'.padStart(C.COL)}`)
  p(BOLD_OFF)
  p(rule('-'))

  items.forEach((item, idx) => {
    p(itemRow(idx, item))
  })

  p(rule('-'))

  // ── TOTALS ────────────────────────────────────────────────────
  p(ALIGN_LEFT)
  const totalCgst = items.reduce((sum, i) => sum + parseFloat(i.cgst_amount || 0), 0)
  const totalSgst = items.reduce((sum, i) => sum + parseFloat(i.sgst_amount || 0), 0)
  const totalTax = totalCgst + totalSgst
  
  p(kv('Sub Total', `Rs.${fmtM(subtotal)}`))
  if (discount > 0) {
    p(kv('Discount', `-Rs.${fmtM(discount)}`))
  }
  if (totalCgst > 0) {
    p(kv('CGST (9%)', `Rs.${fmtM(totalCgst)}`))
  }
  if (totalSgst > 0) {
    p(kv('SGST (9%)', `Rs.${fmtM(totalSgst)}`))
  }
  p(ALIGN_CENTER)
  p(rule('='))
  p(MODE_DH_B)
  pl(`TOTAL  Rs.${fmtM(total)}`)
  p(MODE_NORMAL)
  p(rule('='))

  // ── PAYMENT ───────────────────────────────────────────────────
  const payLabel = payments.length > 0
    ? payments.map(pay => pay.method.toUpperCase()).join('+')
    : (payMethod || 'CASH').toUpperCase()

  p(ALIGN_CENTER, BOLD_ON)
  pl(`-- ${payLabel} PAYMENT --`)
  p(BOLD_OFF, ALIGN_LEFT)

  if (payments.length > 1) {
    payments.forEach(pay => p(kv(`  ${pay.method.toUpperCase()}`, `Rs.${fmtM(pay.amount)}`)))
  } else if ((payMethod === 'cash' || payments[0]?.method === 'cash') && cashGiven > 0) {
    p(kv('  Cash Given', `Rs.${fmtM(cashGiven)}`))
    p(kv('  Change Due', `Rs.${fmtM(changeDue)}`))
  }
  p(ALIGN_CENTER)
  p(rule('='))

  // ── LOYALTY EARNED ────────────────────────────────────────────
  if (loyaltyEarned > 0) {
    p(ALIGN_CENTER)
    p(rule('-'))
    p(BOLD_ON)
    pl('* TRT LOYALTY POINTS *')
    p(BOLD_OFF, ALIGN_LEFT)
    p(kv('  Earned This Bill', `${Math.round(loyaltyEarned)} pts`))
    p(kv('  New Balance', `${Math.round((loyaltyBalance || 0) + loyaltyEarned)} pts`))
    p(MODE_FONTB)
    pl('  T&C apply.')
    p(MODE_NORMAL)
    p(ALIGN_CENTER)
    p(rule('='))
  }

  // ── NOTES ─────────────────────────────────────────────────────
  p(ALIGN_LEFT)
  p(rule('-'))
  p(MODE_FONTB)
  pl('* Goods once sold will not be taken back.')
  p(MODE_NORMAL)
  p(ALIGN_CENTER)
  p(rule('-'))

  // ── SIGNATURE ─────────────────────────────────────────────────
  p(ALIGN_RIGHT)
  pl('Authorized Signatory')
  pl('For TRT GENERAL STORE')
  p(ALIGN_LEFT)
  p(ALIGN_CENTER)

  // ── THANK YOU ─────────────────────────────────────────────────
  p(rule('='))
  p(MODE_DWHB)
  pl('THANK YOU')
  p(MODE_NORMAL)
  pl('Visit Again - We Value Your Business!')
  p(LF)

  // ── T&C ───────────────────────────────────────────────────────
  p(ALIGN_LEFT)
  p(MODE_FONTB)
  p(rule('-'))
  pl('1. Loyalty points carry no cash value.')
  pl('2. TRT may modify/discontinue Loyalty Programme.')
  pl('3. All sales final. Prices subject to change.')
  p(MODE_NORMAL)
  p(ALIGN_CENTER)
  p(rule('='))

  p(FEED_N(5))
  p(CUT)

  return out.join('')
}

export function padUrl(str, len) { return String(str || '').padEnd(len, ' ') }
export function padLn(str, len)  { return String(str || '').padStart(len, ' ') }
export function fmt2(v)          { return fmtM(v) }
