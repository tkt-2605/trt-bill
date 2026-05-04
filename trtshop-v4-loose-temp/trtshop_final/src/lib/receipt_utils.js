// src/lib/receipt_utils.js
// ─────────────────────────────────────────────────────────────
// Shared utility for building thermal receipts (raw ESC/POS)
// ─────────────────────────────────────────────────────────────

export function padUrl(str, len) {
  return String(str || '').padEnd(len, ' ')
}

export function padLn(str, len) {
  return String(str || '').padStart(len, ' ')
}

export function fmt2(v) {
  return parseFloat(v || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
}

export function buildRawReceipt({
  billNumber,
  customerName,
  items,
  total,
  discount,
  subtotal,
  payMethod,
  cashGiven,
  changeDue,
  payments = [],
  printedAt
}) {
  let lines = []
  
  // ESC/POS Initialization
  lines.push('\x1B\x40') // Initialize
  lines.push('\x1B\x61\x01') // Center Align
  lines.push('\x1B\x45\x01') // Bold On
  lines.push('TRT GENERAL STORE\n')
  lines.push('\x1B\x45\x00') // Bold Off
  lines.push('PERAMBALUR - 621212\n')
  lines.push('9047191778\n')
  lines.push('--------------------------------\n')
  
  lines.push('\x1B\x61\x00') // Left Align
  lines.push(`Bill: ${billNumber}\n`)
  lines.push(`Date: ${new Date(printedAt).toLocaleString('en-IN')}\n`)
  lines.push(`Cust: ${customerName || 'Walk-in'}\n`)
  lines.push('--------------------------------\n')
  
  // Items
  items.forEach(i => {
    let name = String(i.products?.name || i.product_name || 'Item').substring(0, 32)
    lines.push(`${name}\n`)
    let desc = `${i.qty} x ${i.sale_unit || 'Unit'}`
    let price = fmt2(i.line_total)
    lines.push(`${padUrl(desc, 18)}${padLn(price, 14)}\n`)
  })
  
  lines.push('--------------------------------\n')
  lines.push(`${padUrl('Subtotal', 18)}${padLn(fmt2(subtotal), 14)}\n`)
  if (discount > 0) {
    lines.push(`${padUrl('Discount', 18)}${padLn('-'+fmt2(discount), 14)}\n`)
  }
  lines.push('\x1B\x45\x01') // Bold On
  lines.push(`${padUrl('Total', 17)}${padLn(fmt2(total), 15)}\n`)
  lines.push('\x1B\x45\x00') // Bold Off
  
  lines.push('--------------------------------\n')
  if (payments && payments.length > 0) {
    payments.forEach(p => {
      let m = String(p.method).toUpperCase()
      lines.push(`${padUrl(m, 18)}${padLn(fmt2(p.amount), 14)}\n`)
    })
  } else {
    lines.push(`${padUrl('PAYMENT', 18)}${padLn(fmt2(total), 14)}\n`)
    if (payMethod === 'cash') {
      lines.push(`${padUrl('CASH', 18)}${padLn(fmt2(cashGiven), 14)}\n`)
      lines.push(`${padUrl('CHANGE', 18)}${padLn(fmt2(changeDue), 14)}\n`)
    }
  }
  
  lines.push('--------------------------------\n')
  lines.push('\x1B\x61\x01') // Center Align
  lines.push('Thank you for shopping!\n\n\n\n\n')
  
  // Cut paper (ESC m)
  lines.push('\x1B\x6D')
  
  return lines.join('')
}
