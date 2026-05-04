import { useState, useEffect, useRef, useCallback } from 'react'
import { supabase } from '../lib/supabase'
import { printThermal, printThermalRaw } from '../lib/print'
import { buildRawReceipt } from '../lib/receipt_utils'
import { fmt, Btn, Modal, Badge, Spinner, Input } from '../components/UI'
import { useBilling, freshBillState } from '../context/BillingContext'
import { useAuth } from '../store/authStore'
import { useLocation, useNavigate } from 'react-router-dom'
import toast from 'react-hot-toast'

const LOYALTY_MODES = [
  { id: 'none',     label: 'None',           icon: '⚪' },
  { id: 'earn',     label: 'Earn Points',    icon: '🪙' },
  { id: 'instant',  label: 'Instant Disc',   icon: '🏷️' }
]

// ─────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────
function resolvePrice(product, saleUnit, qty) {
  const conv = product.unit_conversions?.find(u => u.sale_unit === saleUnit)
  const bpq = conv?.base_unit_qty || 1
  const baseUnits = qty * bpq
  
  const tiers = (product.product_price_tiers || [])
    .filter(t => parseFloat(t.min_base_qty) <= baseUnits)
    .sort((a, b) => b.min_base_qty - a.min_base_qty)
    
  const tier = tiers[0] || null
  const ppu = tier ? tier.price_per_base_unit : product.base_price
  
  return { unitPrice: ppu * bpq, pricePerBase: ppu, tier, bpq }
}

function escHtml(v) {
  return String(v ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function buildReceiptHtml({ billNumber, customerName, items, subtotal, discount, total, payMethod, cashGiven, changeDue, printedAt, payments = [] }) {
  function esc(v) {
    return String(v ?? '')
      .replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
      .replace(/"/g,'&quot;').replace(/'/g,'&#39;')
  }
  const fmt2 = (n) => `₹${parseFloat(n||0).toLocaleString('en-IN',{minimumFractionDigits:2,maximumFractionDigits:2})}`
  const rows = items.map(i => `
    <div style="display:flex;justify-content:space-between;padding:2px 0">
      <div>${esc(i.product_name)}<br><small style="color:#555">${esc(i.qty)} x ${esc(i.sale_unit)}</small></div>
      <div style="white-space:nowrap">${esc(fmt2(i.line_total))}</div>
    </div>`).join('')
  const payRows = payments.length > 0
    ? payments.map(p => `<div style="display:flex;justify-content:space-between">
        <div>${esc(p.method.toUpperCase())}${p.reference_number?` <small>(${esc(p.reference_number)})</small>`:''}</div>
        <div>${esc(fmt2(p.amount))}</div></div>`).join('')
    : `<div style="display:flex;justify-content:space-between">
        <div>Payment (${esc((payMethod||'').toUpperCase())})</div>
        <div>${esc(fmt2(total))}</div></div>
       ${payMethod==='cash'?`<div style="display:flex;justify-content:space-between"><div>Cash</div><div>${esc(fmt2(cashGiven||0))}</div></div>
        <div style="display:flex;justify-content:space-between"><div>Change</div><div>${esc(fmt2(changeDue||0))}</div></div>`:''}`.trim()

  return `<div style="width:74mm;font-family:'Courier New',monospace;font-size:11px">
  <div style="text-align:center;font-weight:700;font-size:13px">TRT</div>
  <div style="text-align:center;color:#555">Sales Receipt</div>
  <hr style="border-top:1px dashed #000">
  <div style="display:flex;justify-content:space-between"><div>Bill</div><div>${esc(billNumber)}</div></div>
  <div style="display:flex;justify-content:space-between"><div>Date</div><div>${esc(new Date(printedAt).toLocaleString('en-IN'))}</div></div>
  <div style="display:flex;justify-content:space-between"><div>Customer</div><div>${esc(customerName||'Walk-in Customer')}</div></div>
  <hr style="border-top:1px dashed #000">
  ${rows}
  <hr style="border-top:1px dashed #000">
  <div style="display:flex;justify-content:space-between"><div>Subtotal</div><div>${esc(fmt2(subtotal))}</div></div>
  ${discount>0?`<div style="display:flex;justify-content:space-between"><div>Discount</div><div>- ${esc(fmt2(discount))}</div></div>`:''}
  <div style="display:flex;justify-content:space-between;font-weight:700;font-size:12px"><div>Total</div><div>${esc(fmt2(total))}</div></div>
  <hr style="border-top:1px dashed #000">
  ${payRows}
  <hr style="border-top:1px dashed #000">
  <div style="text-align:center;color:#555">Thank you</div>
</div>`
}



async function printThermalReceipt(opts, printerName = null) {
  const isTauri = typeof window !== 'undefined' && typeof window.__TAURI_INTERNALS__ !== 'undefined'
  if (isTauri) {
    const raw = buildRawReceipt(opts)
    await printThermalRaw(raw, printerName)
  } else {
    const html = buildReceiptHtml(opts)
    await printThermal(html)
  }
}

// Bill number reserved only at confirm — never on page load
async function reserveBillNumber() {
  const yr = new Date().getFullYear().toString().slice(-2)
  const next = parseInt(yr) + 1
  const { data } = await supabase.rpc('next_bill_number', { p_year: `${yr}${next}` })
  return data
}

// ─────────────────────────────────────────────────────────────
// Loose item barcode: L<price>  e.g. L120, l12.50
// Matched BEFORE any DB lookup — zero latency on scanner.
// ─────────────────────────────────────────────────────────────
const LOOSE_RE = /^[Ll](\d+(?:\.\d{1,2})?)$/

// ─────────────────────────────────────────────────────────────
// ScanSearchBar — live suggestions, all matches always shown
// ─────────────────────────────────────────────────────────────
function ScanSearchBar({ onAddProduct, scanKey }) {
  const inputRef    = useRef(null)
  const dropRef     = useRef(null)
  const debounceRef = useRef(null)

  const [value, setValue]             = useState('')
  const [suggestions, setSuggestions] = useState([])
  const [loading, setLoading]         = useState(false)
  const [open, setOpen]               = useState(false)
  const [activeIdx, setActiveIdx]     = useState(-1)
  const [looseProduct, setLooseProduct] = useState(null)

  // Load the loose item product once on mount
  useEffect(() => {
    async function loadLoose() {
      const { data: settings } = await supabase
        .from('promo_settings').select('loose_product_id').eq('id', 1).single()
      if (!settings?.loose_product_id) return
      const { data: prod } = await supabase
        .from('products')
        .select(`id, name, brand, base_unit, base_price, barcode, discount_ineligible, is_stockable,
                 unit_conversions(sale_unit, base_unit_qty),
                 product_price_tiers(id, min_base_qty, price_per_base_unit, label)`)
        .eq('id', settings.loose_product_id).eq('is_active', true).single()
      if (prod) setLooseProduct(prod)
    }
    loadLoose()
  }, [])

  // Focus whenever scanKey changes (tab switch / mount)
  useEffect(() => { setTimeout(() => inputRef.current?.focus(), 80) }, [scanKey])

  useEffect(() => {
    const handler = (e) => {
      if (!dropRef.current?.contains(e.target) && e.target !== inputRef.current) setOpen(false)
    }
    document.addEventListener('mousedown', handler)
    return () => document.removeEventListener('mousedown', handler)
  }, [])

  // Try to interpret text as a loose barcode. Returns true and fires onAddProduct if matched.
  function tryLooseScan(text) {
    if (!looseProduct) return false
    const m = text.trim().match(LOOSE_RE)
    if (!m) return false
    const price = parseFloat(m[1])
    if (!price || price <= 0) return false
    // Pass a cloned product with the scanned price as base_price.
    // Tiers are cleared so resolvePrice always uses base_price directly.
    // _loosePrice flag prevents deduplication with other loose scans at different prices.
    onAddProduct(
      { ...looseProduct, base_price: price, product_price_tiers: [], _loosePrice: price },
      looseProduct.base_unit,
      1
    )
    return true
  }

  const doSearch = useCallback(async (text) => {
    const q = text.trim()
    if (!q) { setSuggestions([]); setOpen(false); return }

    // Loose barcode shortcut — no DB round-trip, instant response on scanner
    if (tryLooseScan(q)) { setValue(''); setSuggestions([]); setOpen(false); return }

    setLoading(true)
    // Always return ALL matches for both barcode and name/brand
    // Sanitize query to prevent PostgREST filter injection
    const safe = q.replace(/[,()]/g, '')
    const { data } = await supabase
      .from('products')
      .select(`id, name, brand, base_unit, base_price, barcode, discount_ineligible, is_stockable,
               unit_conversions(sale_unit, base_unit_qty),
               product_price_tiers(id, min_base_qty, price_per_base_unit, label)`)
      .eq('is_active', true)
      .or(`barcode.eq.${safe},name.ilike.%${safe}%,brand.ilike.%${safe}%`)
      .limit(10)
    setLoading(false)
    const results = data || []
    setSuggestions(results)
    setOpen(results.length > 0)
    setActiveIdx(-1)
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [looseProduct])

  const handleChange = (e) => {
    const text = e.target.value
    setValue(text)
    clearTimeout(debounceRef.current)
    if (!text.trim()) { setSuggestions([]); setOpen(false); return }
    debounceRef.current = setTimeout(() => doSearch(text), 180)
  }

  const pickProduct = (product) => {
    onAddProduct(product, product.base_unit, 1)
    setValue('')
    setSuggestions([])
    setOpen(false)
    setActiveIdx(-1)
    setTimeout(() => inputRef.current?.focus(), 60)
  }

  const handleKeyDown = (e) => {
    if (e.key === 'ArrowDown') { e.preventDefault(); setActiveIdx(i => Math.min(i + 1, suggestions.length - 1)) }
    else if (e.key === 'ArrowUp') { e.preventDefault(); setActiveIdx(i => Math.max(i - 1, 0)) }
    else if (e.key === 'Enter') {
      // Try loose scan first (handles scanner input that fires Enter immediately)
      if (tryLooseScan(value)) { setValue(''); setSuggestions([]); setOpen(false); return }
      if (activeIdx >= 0 && suggestions[activeIdx]) pickProduct(suggestions[activeIdx])
      else if (suggestions.length === 1) pickProduct(suggestions[0])
      else if (value.trim()) doSearch(value.trim())
    }
    else if (e.key === 'Escape') setOpen(false)
  }

  return (
    <div style={{ position: 'relative', flex: 1 }}>
      <div style={{ position: 'relative' }}>
        <span style={{ position: 'absolute', left: 18, top: '50%', transform: 'translateY(-50%)', fontSize: 16, pointerEvents: 'none', opacity: 0.55 }}>🔍</span>
        <input
          ref={inputRef}
          value={value}
          onChange={handleChange}
          onKeyDown={handleKeyDown}
          onFocus={() => { if (suggestions.length) setOpen(true) }}
          placeholder="Scan barcode or type product name..."
          autoComplete="off"
          style={{
            width: '100%', padding: '14px 50px 14px 48px',
            background: 'rgba(255,255,255,0.1)', border: '2px solid rgba(255,255,255,0.2)',
            borderRadius: 12, color: '#fff', fontSize: 16,
            fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', boxSizing: 'border-box',
          }}
          onFocusCapture={e => { e.target.style.borderColor = 'var(--accent)' }}
          onBlurCapture={e => { e.target.style.borderColor = 'rgba(255,255,255,0.2)' }}
        />
        <div style={{ position: 'absolute', right: 16, top: '50%', transform: 'translateY(-50%)', pointerEvents: 'none' }}>
          {loading ? <Spinner size={16} color="var(--accent)" />
            : <kbd style={{ fontSize: 10, background: 'rgba(255,255,255,0.15)', color: 'rgba(255,255,255,0.5)', padding: '3px 7px', borderRadius: 5, fontWeight: 700, fontFamily: 'var(--font)' }}>↵</kbd>}
        </div>
      </div>

      {open && suggestions.length > 0 && (
        <div ref={dropRef} style={{
          position: 'absolute', top: 'calc(100% + 6px)', left: 0, right: 0, zIndex: 9999,
          background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 14, overflow: 'hidden',
          boxShadow: '0 20px 60px rgba(0,0,0,0.35)',
        }}>
          {suggestions.map((p, idx) => {
            const isActive = idx === activeIdx
            return (
              <div key={p.id} onMouseDown={() => pickProduct(p)} onMouseEnter={() => setActiveIdx(idx)}
                style={{
                  display: 'flex', alignItems: 'center', justifyContent: 'space-between',
                  padding: '12px 18px', cursor: 'pointer',
                  background: isActive ? 'var(--accent)' : 'transparent',
                  borderBottom: idx < suggestions.length - 1 ? '1px solid var(--border)' : 'none',
                  transition: 'background 0.1s',
                }}>
                <div style={{ minWidth: 0 }}>
                  <div style={{ fontWeight: 800, fontSize: 14, color: isActive ? '#fff' : 'var(--ink)', whiteSpace: 'nowrap', overflow: 'hidden', textOverflow: 'ellipsis' }}>
                    {p.name}
                  </div>
                  <div style={{ fontSize: 11, fontWeight: 600, color: isActive ? 'rgba(255,255,255,0.7)' : 'var(--text3)', marginTop: 2 }}>
                    {[p.brand, p.base_unit, p.barcode && `# ${p.barcode}`].filter(Boolean).join(' · ')}
                  </div>
                </div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 16, color: isActive ? '#fff' : 'var(--accent)', flexShrink: 0, marginLeft: 16 }}>
                  {fmt(p.base_price)}
                </div>
              </div>
            )
          })}
          <div style={{ padding: '5px 16px', fontSize: 10, color: 'var(--text3)', fontWeight: 600, background: 'var(--bg3)', borderTop: '1px solid var(--border)', display: 'flex', gap: 14 }}>
            <span>↑↓ navigate</span><span>↵ add to bill</span><span>Esc close</span>
          </div>
        </div>
      )}
    </div>
  )
}

// ─────────────────────────────────────────────────────────────
// SingleBill
// ─────────────────────────────────────────────────────────────
function SingleBill({ bill, customers, promo, onUpdate, onComplete }) {
  const { user } = useAuth()
  const [customerModal, setCustomerModal] = useState(false)
  const [payModal, setPayModal]           = useState(false)
  const [saving, setSaving]               = useState(false)
  const [custSearch, setCustSearch]       = useState('')
  const [refNum, setRefNum]               = useState('')
  const [cashGivenInput, setCashGivenInput] = useState('')
  const [monthSpend, setMonthSpend]       = useState(0)
  const [discountType, setDiscountType]   = useState('flat') // 'flat' | 'percent'

  const { items, customer, discount, payMethod, loyaltyMode = 'none', pointsUsedInput = '', splitPayments = [] } = bill

  function resetCheckoutUiState() {
    setPayModal(false)
    setRefNum('')
    setCashGivenInput('')
    setDiscountType('flat')
  }

  useEffect(() => {
    loadLoyalty()
  }, [customer.id])

  async function loadLoyalty() {
    const { data, error } = await supabase.rpc('get_customer_eligible_spend', { p_customer_id: customer.id })
    const spent = data || 0
    if (!error) setMonthSpend(spent)
    
    // Default to 'earn' if registered customer AND (already eligible OR first bill of the session)
    // Actually, most retail systems default to 'earn' for all registered customers to show progress.
    const isEligible = promo?.is_active && customer.id !== 1 && spent >= (promo?.threshold_amount || 0)
    onUpdate({ 
      loyaltyMode: isEligible ? 'earn' : 'none', 
      pointsUsedInput: '' 
    })
  }

  function addProduct(product, saleUnit, qty = 1) {
    const existing = items.findIndex(i => i.product_id === product.id && i.sale_unit === saleUnit)
    let newItems
    if (existing >= 0) {
      const newQty = items[existing].qty + qty
      const r2 = resolvePrice(product, saleUnit, newQty)
      newItems = items.map((item, idx) => idx === existing ? {
        ...item, qty: newQty, unit_price: r2.unitPrice, price_per_base: r2.pricePerBase,
        tier: r2.tier, base_units: newQty * r2.bpq, line_total: parseFloat((r2.unitPrice * newQty).toFixed(2)),
      } : item)
    } else {
      const r = resolvePrice(product, saleUnit, qty)
      newItems = [...items, {
        _uid: `${Date.now()}-${Math.random()}`,
        product_id: product.id, product_name: product.name, brand: product.brand,
        sale_unit: saleUnit, base_unit: product.base_unit, qty, bpq: r.bpq,
        unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier,
        base_units: qty * r.bpq, line_total: parseFloat((r.unitPrice * qty).toFixed(2)),
        _product: product,
      }]
    }
    onUpdate({ items: newItems })
    toast.success(`${product.name} added`, { duration: 900 })
  }

  function updateQty(uid, qty) {
    if (qty <= 0) { onUpdate({ items: items.filter(i => i._uid !== uid) }); return }
    onUpdate({
      items: items.map(item => {
        if (item._uid !== uid) return item
        const r = resolvePrice(item._product, item.sale_unit, qty)
        return { ...item, qty, unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier, bpq: r.bpq, base_units: qty * r.bpq, line_total: parseFloat((r.unitPrice * qty).toFixed(2)) }
      })
    })
  }

  function changeUnit(uid, newUnit) {
    onUpdate({
      items: items.map(item => {
        if (item._uid !== uid) return item
        const r = resolvePrice(item._product, newUnit, item.qty)
        return { ...item, sale_unit: newUnit, unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier, bpq: r.bpq, base_units: item.qty * r.bpq, line_total: parseFloat((r.unitPrice * item.qty).toFixed(2)) }
      })
    })
  }

  const subtotal = items.reduce((s, i) => s + i.line_total, 0)
  
  // Loyalty calculations
  const eligibleSubtotal = items.filter(i => !i._product?.discount_ineligible).reduce((s, i) => s + i.line_total, 0)
  const isThresholdMet = promo?.is_active && monthSpend >= promo.threshold_amount

  // Keep loyalty mode fully user-controlled so selecting "None" re-enables credit payment.

  const loyaltyDiscount = (promo?.is_active && isThresholdMet && loyaltyMode === 'instant') ? (eligibleSubtotal * (promo.discount_percent / 100)) : 0
  
  const manualDiscount = discountType === 'flat' 
    ? (parseFloat(discount) || 0) 
    : (subtotal * (parseFloat(discount) || 0) / 100)

  const discountBeforePoints = manualDiscount + loyaltyDiscount
  const remainingSubtotal = Math.max(0, subtotal - discountBeforePoints)
  const parsedPointsInput = parseFloat(pointsUsedInput) || 0
  const pointsUsed = Math.min(parsedPointsInput, Math.max(0, customer.loyalty_points || 0), remainingSubtotal)

  const discountCapped = discountBeforePoints + pointsUsed
  const total    = Math.max(0, subtotal - discountCapped)
  const cashGiven = parseFloat(cashGivenInput) || 0
  const changeDue = Math.max(0, cashGiven - total)

  async function saveAsQuotation() {
    if (!items.length) { toast.error('Add items first'); return }
    if (customer.id === 1) { toast.error('Select a customer for quotation'); return }
    setSaving(true)
    try {
      const idemKey = crypto.randomUUID ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`;
      const payload = {
        idempotency_key: idemKey,
        operator_id:  user?.id || null,
        customer_id:  customer.id,
        subtotal:     parseFloat(subtotal.toFixed(2)),
        discount:     parseFloat(discountCapped.toFixed(2)),
        total_amount: parseFloat(total.toFixed(2)),
        items: items.map(i => ({
          product_id:    i.product_id,
          sale_unit:     i.sale_unit,
          qty:           i.qty,
          base_units:    i.base_units,
          unit_price:    i.unit_price,
          price_per_base:i.price_per_base,
          line_total:    i.line_total,
        }))
      }

      const { data: result, error: rpcErr } = await supabase.rpc('create_quotation', { p_data: payload })
      if (rpcErr) throw rpcErr
      if (result?.error) throw new Error(result.error)

      toast.success(`Quotation ${result.quotation_number} saved!`)
      resetCheckoutUiState()
      onUpdate({ ...freshBillState(), label: 'New Bill' })
    } catch (e) {
      toast.error(e.message || 'Failed to save quotation')
    } finally {
      setSaving(false)
    }
  }

  async function confirmBill() {
    if (!items.length) { toast.error('Add items first'); return }
    const totalCredit = splitPayments.length > 0 
      ? splitPayments.filter(p => p.method === 'credit').reduce((s, p) => s + (parseFloat(p.amount) || 0), 0)
      : (payMethod === 'credit' ? total : 0)

    if (totalCredit > 0) {
      if (customer.id === 1) { toast.error('Select a customer for credit'); return }
      const newBal = (customer.balance || 0) + totalCredit
      if (newBal > (customer.credit_limit || 0)) {
        toast.error(`Credit limit exceeded! Limit: ${fmt(customer.credit_limit)}, New Balance: ${fmt(newBal)} (Current: ${fmt(customer.balance)})`); return
      }
    }

    if (splitPayments.length === 0 && payMethod === 'cash' && cashGiven < total) {
      toast.error(`Cash given is less than total. Need at least ${fmt(total)}.`)
      return
    }
    const shouldAutoPrint = !bill.isEditParams

    setSaving(true)
    try {
      // ── Single atomic RPC — handles stock lock, bill creation, stock deduction,
      //    and credit update in ONE Postgres transaction. No race conditions possible.
      const idempotencyKey = crypto.randomUUID ? crypto.randomUUID() : `${Date.now()}-${Math.random()}`;
      const payTotal = parseFloat(total.toFixed(2))
      const payload = {
        idempotency_key: idempotencyKey,
        operator_id:  user?.id || null,
        customer_id:  customer.id,
        subtotal:     parseFloat(subtotal.toFixed(2)),
        discount:     parseFloat(discountCapped.toFixed(2)),
        total_amount: payTotal,
        payments: splitPayments.length > 0 ? splitPayments : [{ method: payMethod, amount: payTotal, reference_number: refNum || null }],
        notes:        null,
        items: items.map(i => ({
          product_id:    i.product_id,
          sale_unit:     i.sale_unit,
          qty:           i.qty,
          base_units:    i.base_units,
          unit_price:    i.unit_price,
          price_per_base:i.price_per_base,
          tier_id:       i.tier?.id?.toString() || '',
          tier_label:    i.tier?.label || '',
          line_total:    i.line_total,
        })),
        loyalty_mode: loyaltyMode === 'earn' ? 'earn' : loyaltyMode === 'instant' ? 'instant' : 'none',
        points_used: promo?.is_active ? pointsUsed : 0
      }

      if (bill.replacesBillId) {
        payload.replaces_bill_id = bill.replacesBillId
      }

      let result, rpcErr;
      if (bill.isEditParams) {
        payload.bill_id = bill.bill_id;
        const res = await supabase.rpc('update_complete_bill', { p_data: payload })
        result = res.data; rpcErr = res.error;
      } else {
        const res = await supabase.rpc('create_complete_bill', { p_data: payload })
        result = res.data; rpcErr = res.error;
      }

      if (rpcErr) throw rpcErr
      if (result?.error) throw new Error(result.error)

      // Log split payments audit and cash-counter movements
      const finalPayments = splitPayments.length > 0 ? splitPayments : [{ method: payMethod, amount: payTotal, reference_number: refNum || null }]
      
      try {
        await supabase.from('activity_log').insert({
          user_id: user?.id || null,
          action: bill.isEditParams ? 'EDIT_BILL' : 'CREATE_BILL',
          entity_type: 'bill',
          entity_id: result.id,
          details: {
            bill_number: result.bill_number,
            customer_name: customer.name,
            total_amount: payTotal,
            payments: finalPayments,
            discount_capped: discountCapped,
            points_used: pointsUsed,
            points_added: 0 // Placeholder or calculated if possible
          },
        })
      } catch (_) {}

      // ── Handle Cash Counter REVERSAL for the old bill ──
      if (bill.replacesBillId && bill.replacesBillCash > 0) {
        try {
          await logCashCounterMovement({
            amount: parseFloat(bill.replacesBillCash.toFixed(2)),
            direction: 'out',
            sourceType: 'bill_cancel_refund',
            sourceId: bill.replacesBillId,
            reference: bill.replacesBillNumber,
            meta: {
              reason: 'Replaced by ' + result.bill_number,
              new_bill_id: result.id
            }
          })
        } catch (_) {}
      }

      // Log only the CASH movements to the cash counter
      for (const p of finalPayments) {
        if (p.method === 'cash') {
          const cashMeta = { bill_number: result.bill_number, bill_id: result.id, customer_name: customer.name, amount: p.amount }
          try {
            await supabase.rpc('record_cash_movement', {
              p_amount: p.amount,
              p_direction: 'in',
              p_source_type: 'bill_sale',
              p_source_id: result.id,
              p_user_id: user?.id || null,
              p_payment_method: 'cash',
              p_reference: result.bill_number,
              p_meta: cashMeta,
            })
          } catch (_) {
             // Fallback to plain activity log for cash counter tracking if RPC fails
             await supabase.from('activity_log').insert({ action: 'CASH_SALE_IN', entity_type: 'cash_counter', details: cashMeta }).catch(()=>{})
          }
        }
      }

      // Update quotation status if converted
      if (bill.quotation_id && !bill.isEditParams) {
        await supabase.from('quotations').update({ status: 'converted' }).eq('id', bill.quotation_id)
      }

      // Auto-print receipt for new bills (fast counter workflow).
      if (!bill.isEditParams) {
        try {
          await printThermalReceipt({
            billNumber: result.bill_number,
            customerName: customer.name,
            items,
            subtotal,
            discount: discountCapped,
            total,
            payMethod,
            cashGiven,
            changeDue,
            payments: finalPayments,
            printedAt: new Date().toISOString()
          }, promo?.thermal_printer_name || null)
        } catch (printErr) {
          toast.error(typeof printErr === 'string' ? printErr : (printErr?.message || 'Print Failed'))
        }
      }

      // Fast counter flow: immediately reset to a fresh bill after successful save.
      resetCheckoutUiState()
      onComplete({ bill: { id: result.id, bill_number: result.bill_number }, isEdit: bill.isEditParams })
    } catch (e) {
      toast.error(e.message || 'Failed to save bill')
    } finally {
      setSaving(false)
    }
  }

  // ── Done screen ─────────────────────────────────────────────
  if (bill.done) {
    const done = bill.done
    return (
      <div className="fade-up" style={{ display: 'flex', alignItems: 'center', justifyContent: 'center', flex: 1, padding: 32 }}>
        <div style={{ textAlign: 'center', maxWidth: 460, width: '100%' }}>
          <div style={{ fontSize: 64, marginBottom: 10 }}>✅</div>
          <h2 style={{ fontSize: 28, fontWeight: 900, color: 'var(--green)', marginBottom: 6 }}>{done.isEdit ? 'Bill Updated!' : 'Bill Done!'}</h2>
          <div style={{ fontFamily: 'var(--mono)', color: 'var(--accent)', fontSize: 14, marginBottom: 22 }}>{done.bill.bill_number} · {fmt(done.total)}</div>
          <div style={{ background: 'var(--bg)', border: '2px solid var(--border)', borderRadius: 14, padding: 18, marginBottom: 22, textAlign: 'left' }}>
            {done.items.map((item, i) => (
              <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '7px 0', borderBottom: i < done.items.length - 1 ? '1px solid var(--border)' : 'none', fontSize: 13, fontWeight: 600 }}>
                <span>{item.product_name} × {item.qty} {item.sale_unit}</span>
                <span style={{ fontFamily: 'var(--mono)' }}>{fmt(item.line_total)}</span>
              </div>
            ))}
            <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 10, paddingTop: 10, borderTop: '2px solid var(--border)', fontSize: 16, fontWeight: 900 }}>
              <span>Total</span><span style={{ color: 'var(--green)', fontFamily: 'var(--mono)' }}>{fmt(done.total)}</span>
            </div>
          </div>
          <div style={{ display: 'flex', gap: 10, justifyContent: 'center' }}>
            <Btn onClick={() => onUpdate({ ...freshBillState(), label: 'New Bill' })} size="lg" variant="primary">New Bill ⊕</Btn>
            <Btn onClick={() => window.open('/bills', '_blank')} size="lg" variant="ghost">View Bills</Btn>
          </div>
        </div>
      </div>
    )
  }

  const filteredCustomers = customers.filter(c => {
    if (!custSearch) return true
    const q = custSearch.toLowerCase().trim()
    return (
      c.name.toLowerCase().includes(q) ||
      (c.phone && c.phone.toLowerCase().includes(q)) ||
      String(c.id).includes(q)
    )
  })

  return (
    <div style={{ display: 'flex', flex: 1, overflow: 'hidden' }}>
      {/* LEFT — items */}
      <div style={{ flex: 1, display: 'flex', flexDirection: 'column', overflow: 'hidden' }}>
        <div style={{ flex: 1, overflowY: 'auto', padding: 20 }}>
          {items.length === 0 && (
            <div style={{ textAlign: 'center', padding: '80px 20px', color: 'var(--text3)' }}>
              <div style={{ fontSize: 52, marginBottom: 14 }}>📦</div>
              <div style={{ fontSize: 17, fontWeight: 700 }}>Scan or search a product to start</div>
              <div style={{ fontSize: 13, marginTop: 6, fontWeight: 600 }}>Type name, brand, or scan barcode</div>
            </div>
          )}
          {items.map(item => (
            <div key={item._uid} className="slide-in" style={{
              background: 'var(--bg2)', border: '2px solid var(--border)',
              borderRadius: 14, padding: '13px 16px', marginBottom: 10,
              display: 'flex', alignItems: 'center', gap: 12,
            }}>
              <div style={{ flex: 1, minWidth: 0 }}>
                <div style={{ fontWeight: 800, fontSize: 15, marginBottom: 3 }} className="truncate">{item.product_name}</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>
                  {item.brand && <span>{item.brand} · </span>}
                  {fmt(item.unit_price)}/{item.sale_unit}
                  {item.tier && <span style={{ marginLeft: 8 }}><Badge color="var(--amber)">{item.tier.label}</Badge></span>}
                </div>
              </div>
              <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <button onClick={() => updateQty(item._uid, item.qty - 1)} style={{ width: 34, height: 34, borderRadius: 9, border: '2px solid var(--border)', background: 'var(--bg3)', cursor: 'pointer', fontSize: 18, fontWeight: 700, display: 'flex', alignItems: 'center', justifyContent: 'center' }}>−</button>
                <input
                  type="number" min={1} value={item.qty}
                  onChange={e => { const v = parseInt(e.target.value); if (!isNaN(v) && v > 0) updateQty(item._uid, v) }}
                  onFocus={e => { e.target.style.borderColor = 'var(--accent)'; e.target.select() }}
                  onBlur={e => { e.target.style.borderColor = 'var(--border)'; const v = parseInt(e.target.value); if (!v || v < 1) updateQty(item._uid, 1) }}
                  style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 15, width: 52, textAlign: 'center',
                    background: 'var(--bg)', border: '2px solid var(--border)', borderRadius: 8,
                    padding: '4px 4px', color: 'var(--ink)', outline: 'none' }}
                />
                <button onClick={() => updateQty(item._uid, item.qty + 1)} style={{ width: 34, height: 34, borderRadius: 9, border: '2px solid var(--border)', background: 'var(--bg3)', cursor: 'pointer', fontSize: 18, fontWeight: 700, display: 'flex', alignItems: 'center', justifyContent: 'center' }}>+</button>
              </div>
              {item._product?.unit_conversions?.length > 0 && (
                <select value={item.sale_unit} onChange={e => changeUnit(item._uid, e.target.value)}
                  style={{ background: 'var(--bg3)', border: '2px solid var(--border)', borderRadius: 9, padding: '6px 10px', fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700, cursor: 'pointer' }}>
                  <option value={item.base_unit}>{item.base_unit}</option>
                  {item._product.unit_conversions.map(u => <option key={u.sale_unit} value={u.sale_unit}>{u.sale_unit}</option>)}
                </select>
              )}
              <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 16, minWidth: 84, textAlign: 'right', color: 'var(--ink)' }}>{fmt(item.line_total)}</div>
              <button onClick={() => onUpdate({ items: items.filter(i => i._uid !== item._uid) })}
                style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 8, width: 32, height: 32, cursor: 'pointer', color: 'var(--red)', fontSize: 15, display: 'flex', alignItems: 'center', justifyContent: 'center' }}>✕</button>
            </div>
          ))}
        </div>
      </div>

      {/* RIGHT — summary */}
      <div style={{ width: 340, display: 'flex', flexDirection: 'column', background: 'var(--bg2)', borderLeft: '2px solid var(--border)', flexShrink: 0 }}>
        {bill.replacesBillId && (
          <div style={{ background: 'var(--amber)', color: '#fff', padding: '10px 18px', fontSize: 13, fontWeight: 900, display: 'flex', alignItems: 'center', gap: 10 }}>
            <span>🔄 REPLACING BILL {bill.replacesBillNumber}</span>
          </div>
        )}
        <div style={{ padding: '16px 18px', borderBottom: '2px solid var(--border)' }}>
          <div style={{ fontSize: 10, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>Customer</div>
          <button onClick={() => { setCustSearch(''); setCustomerModal(true) }} style={{
            width: '100%', background: 'var(--bg3)', border: '2px solid var(--border)',
            borderRadius: 10, padding: '11px 14px', cursor: 'pointer',
            display: 'flex', justifyContent: 'space-between', alignItems: 'center',
            fontFamily: 'var(--font)', fontWeight: 700, fontSize: 14, color: 'var(--ink)',
          }}>
            <span>👤 {customer.name}{customer.loyalty_points > 0 ? ` ⭐ ${fmt(customer.loyalty_points)} pts` : ''}</span>
            <span style={{ fontSize: 10, color: 'var(--text3)' }}>change</span>
          </button>
          {customer.id !== 1 && (
            <div style={{ 
              marginTop: 7, 
              fontSize: 12, 
              fontWeight: 700, 
              padding: '5px 10px', 
              borderRadius: 7,
              background: customer.balance < 0 ? 'var(--blue-bg)' : customer.balance > 0 ? 'var(--amber-bg)' : 'transparent',
              color: customer.balance < 0 ? 'var(--blue)' : customer.balance > 0 ? 'var(--amber)' : 'inherit'
            }}>
              {customer.balance < 0 ? `💰 Store Credit: ${fmt(Math.abs(customer.balance))}` : customer.balance > 0 ? `⚠ Outstanding: ${fmt(customer.balance)}` : ''}
            </div>
          )}
        </div>

        <div style={{ flex: 1, overflowY: 'auto', padding: '8px 18px' }}>
          {items.length === 0
            ? <div style={{ textAlign: 'center', padding: '28px 0', color: 'var(--text3)', fontSize: 13, fontWeight: 600 }}>No items yet</div>
            : items.map(item => (
              <div key={item._uid} style={{ display: 'flex', justifyContent: 'space-between', padding: '7px 0', borderBottom: '1px solid var(--border)', fontSize: 13 }}>
                <span style={{ color: 'var(--text2)', fontWeight: 600 }} className="truncate">{item.product_name} ×{item.qty}</span>
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 700, flexShrink: 0, marginLeft: 10 }}>{fmt(item.line_total)}</span>
              </div>
            ))
          }
        </div>

        <div style={{ padding: '14px 18px', borderTop: '2px solid var(--border)' }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: 10, marginBottom: 12 }}>
            <span style={{ fontSize: 13, fontWeight: 700, color: 'var(--text2)', whiteSpace: 'nowrap' }}>Manual Discount</span>
            <div style={{ display: 'flex', background: 'var(--bg2)', borderRadius: 10, padding: 4, gap: 4 }}>
              <button 
                onClick={() => setDiscountType('flat')} 
                style={{ padding: '4px 10px', fontSize: 13, fontWeight: 700, borderRadius: 8, border: 'none', background: discountType === 'flat' ? 'var(--accent)' : 'transparent', color: discountType === 'flat' ? '#fff' : 'var(--text3)', cursor: 'pointer' }}
              >₹</button>
              <button 
                onClick={() => setDiscountType('percent')} 
                style={{ padding: '4px 10px', fontSize: 13, fontWeight: 700, borderRadius: 8, border: 'none', background: discountType === 'percent' ? 'var(--accent)' : 'transparent', color: discountType === 'percent' ? '#fff' : 'var(--text3)', cursor: 'pointer' }}
              >%</button>
            </div>
            <input type="number" min={0} value={discount || ''} onChange={e => onUpdate({ discount: e.target.value })} placeholder="0"
              style={{ flex: 1, minWidth: 0, boxSizing: 'border-box', background: 'var(--bg)', border: '2px solid var(--border)', borderRadius: 9, padding: '8px 12px', fontSize: 15, fontFamily: 'var(--mono)', fontWeight: 700, outline: 'none', color: 'var(--ink)' }}
              onFocus={e => e.target.style.borderColor = 'var(--accent)'}
              onBlur={e => e.target.style.borderColor = 'var(--border)'}
            />
          </div>
          
          {/* Loyalty Section */}
          {promo?.is_active && customer.id !== 1 && (
            <div style={{ marginBottom: 16, borderTop: '2px solid var(--border)', paddingTop: 12 }}>
              <div style={{ display:'flex', justifyContent:'space-between', alignItems:'center', marginBottom:10 }}>
                <span style={{ fontSize:11, fontWeight:800, color:'var(--text3)', textTransform:'uppercase' }}>Loyalty & Rewards</span>
                {customer.loyalty_points > 0 && (
                  <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                    <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text2)' }}>Balance: {fmt(customer.loyalty_points)}</span>
                    <input 
                      type="number" min={0} max={customer.loyalty_points} step="any"
                      value={pointsUsedInput} 
                      onChange={e => onUpdate({ pointsUsedInput: e.target.value })}
                      placeholder="Pts to use"
                      style={{ 
                        width: 80, padding: '4px 8px', borderRadius: 8, border: '2px solid var(--border)',
                        background: 'var(--bg)', color: 'var(--ink)', fontSize: 12, fontFamily: 'var(--mono)', fontWeight: 700, outline: 'none'
                      }}
                      onFocus={e => e.target.style.borderColor = 'var(--accent)'}
                      onBlur={e => e.target.style.borderColor = 'var(--border)'}
                    />
                  </div>
                )}
              </div>

              <div style={{ background:'var(--bg)', borderRadius:10, padding:10, marginBottom:10, border:'2px solid var(--border)' }}>
                <div style={{ display:'flex', justifyContent:'space-between', fontSize:12, fontWeight:600, marginBottom:6 }}>
                  <span style={{ color:'var(--text2)' }}>Month Spends (Eligible)</span>
                  <span style={{ color: isThresholdMet ? 'var(--green)' : 'var(--ink)' }}>{fmt(monthSpend)} / {fmt(promo?.threshold_amount || 0)}</span>
                </div>
                <div style={{ height:6, background:'var(--bg3)', borderRadius:3, overflow:'hidden', position:'relative' }}>
                  <div style={{ position:'absolute', left:0, top:0, bottom:0, background: isThresholdMet ? 'var(--green)' : 'var(--accent)', width: `${Math.min(100, (monthSpend / (promo?.threshold_amount || 1)) * 100)}%`, transition:'width 0.3s' }} />
                </div>
              </div>

              {isThresholdMet && (
                <div style={{ display:'grid', gridTemplateColumns:'repeat(3,1fr)', gap:6 }}>
                  {LOYALTY_MODES.map(m => (
                    <button key={m.id} onClick={() => onUpdate({ loyaltyMode: m.id, ...(m.id === 'none' ? { pointsUsedInput: '' } : {}) })} style={{
                      padding: '8px 4px', borderRadius: 8, cursor: 'pointer', fontSize: 10, fontWeight: 700,
                      border: `2px solid ${loyaltyMode === m.id ? 'var(--accent)' : 'var(--border)'}`,
                      background: loyaltyMode === m.id ? 'var(--bg3)' : 'var(--bg)',
                      display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 4, fontFamily: 'var(--font)',
                    }}>
                      <span>{m.icon}</span>
                      <span>{m.label}</span>
                    </button>
                  ))}
                </div>
              )}
            </div>
          )}

          <div style={{ background: 'var(--bg3)', borderRadius: 13, padding: '13px 15px', marginBottom: 14 }}>
            <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--text2)', marginBottom: 6 }}>
              <span>Subtotal</span><span style={{ fontFamily: 'var(--mono)' }}>{fmt(subtotal)}</span>
            </div>
            {manualDiscount > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--green)', marginBottom: 6 }}>
                <span>Manual Discount {discountType === 'percent' ? `(+${discount}%)` : ''}</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(manualDiscount)}</span>
              </div>
            )}
            {loyaltyDiscount > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--accent)', marginBottom: 6 }}>
                <span>Loyalty Discount ({promo?.discount_percent}%)</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(loyaltyDiscount)}</span>
              </div>
            )}
            {pointsUsed > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--amber)', marginBottom: 6 }}>
                <span>Points Used</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(pointsUsed)}</span>
              </div>
            )}
            <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 22, fontWeight: 900, borderTop: '2px solid var(--border)', paddingTop: 10, marginTop: 6 }}>
              <span>Total</span>
              <span style={{ fontFamily: 'var(--mono)', color: 'var(--ink)' }}>{fmt(total)}</span>
            </div>
          </div>
          <div style={{ display: 'flex', gap: 10 }}>
            <Btn onClick={() => { if (items.length) setPayModal(true) }} variant="success" size="md"
              style={{ flex: 1, fontSize: 14 }} disabled={!items.length}>
              Checkout →
            </Btn>
            <Btn onClick={saveAsQuotation} variant="ghost" size="md"
              style={{ padding: '0 16px', fontSize: 14 }} disabled={!items.length || saving}>
              Save as Quote
            </Btn>
          </div>
        </div>
      </div>

      {/* Customer modal */}
      <Modal open={customerModal} onClose={() => setCustomerModal(false)} title="Select Customer" width={800}>
        <input value={custSearch} onChange={e => setCustSearch(e.target.value)} autoFocus placeholder="Search by name, phone or ID…"
          style={{ width: '100%', padding: '10px 14px', background: 'var(--bg3)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)', marginBottom: 12, boxSizing: 'border-box' }}
          onFocus={e => e.target.style.borderColor = 'var(--accent)'}
          onBlur={e => e.target.style.borderColor = 'var(--border)'}
        />
        <div style={{ display: 'flex', flexDirection: 'column', gap: 7, maxHeight: 340, overflowY: 'auto' }}>
          {filteredCustomers.map(c => (
            <button key={c.id} onClick={() => { 
                onUpdate({ 
                  customer: c, 
                  loyaltyMode: (promo?.is_active && c.id !== 1) ? 'earn' : 'none', 
                  pointsUsedInput: '' 
                }); 
                setCustomerModal(false) 
              }} style={{
              width: '100%', background: customer.id === c.id ? 'var(--accent)' : 'var(--bg)',
              border: `2px solid ${customer.id === c.id ? 'var(--accent)' : 'var(--border)'}`,
              borderRadius: 10, padding: '10px 15px', cursor: 'pointer',
              display: 'flex', justifyContent: 'space-between', alignItems: 'center',
              fontFamily: 'var(--font)', color: customer.id === c.id ? '#fff' : 'var(--ink)',
            }}>
              <div style={{ textAlign: 'left' }}>
                <div style={{ fontWeight: 800, fontSize: 14 }}>{c.name}</div>
                <div style={{ fontSize: 11, fontWeight: 600, opacity: 0.7, marginTop: 1 }}>
                  {c.phone ? `📞 ${c.phone}` : ''}{c.phone ? '  ·  ' : ''}ID: {c.id}
                  {c.loyalty_points > 0 ? `  ·  ⭐ ${parseFloat(c.loyalty_points).toFixed(0)} pts` : ''}
                </div>
              </div>
              {c.balance > 0 && <span style={{ fontSize: 11, fontWeight: 700, opacity: 0.8, flexShrink: 0, marginLeft: 8 }}>Due: {fmt(c.balance)}</span>}
            </button>
          ))}
          {filteredCustomers.length === 0 && <div style={{ textAlign: 'center', padding: 20, color: 'var(--text3)', fontWeight: 600 }}>No customers found</div>}
        </div>
      </Modal>

      {/* Payment modal */}
      <Modal open={payModal} onClose={() => setPayModal(false)} title="Payment" width={500}>
        <div style={{ textAlign: 'center', marginBottom: 20 }}>
          <div style={{ fontFamily: 'var(--mono)', fontSize: 40, fontWeight: 900, color: 'var(--ink)' }}>{fmt(total)}</div>
          <div style={{ fontSize: 13, color: 'var(--text2)', fontWeight: 600, marginTop: 4 }}>{customer.name} · {items.length} item(s)</div>
        </div>

        {splitPayments.length === 0 ? (
          <>
            {/* Standard Mode */}
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(2,1fr)', gap: 10, marginBottom: 20 }}>
              {[
                { id:'cash', icon:'💵', label:'Cash', color:'var(--green)' },
                { id:'upi', icon:'📱', label:'UPI', color:'var(--blue)' },
                { id:'bank', icon:'🏦', label:'Transfer', color:'var(--blue)' },
                { id:'cheque', icon:'🎫', label:'Cheque', color:'var(--amber)' },
                { id:'credit', icon:'📋', label:'Credit', color:'var(--amber)' }
              ].map(m => {
                const balance = customer.balance || 0
                const hasStoreCredit = balance < 0
                const displayLabel = m.id === 'credit' ? (hasStoreCredit ? 'Store Credit' : 'Credit') : m.label
                const isDisabled = m.id === 'credit' && (loyaltyMode !== 'none' || pointsUsed > 0 || manualDiscount > 0)
                
                return (
                  <button key={m.id} onClick={() => { if (!isDisabled) onUpdate({ payMethod: m.id }) }} style={{
                    padding: '12px 8px', borderRadius: 12, cursor: isDisabled ? 'not-allowed' : 'pointer',
                    opacity: isDisabled ? 0.4 : 1,
                    border: `3px solid ${payMethod === m.id ? m.color : 'var(--border)'}`,
                    background: payMethod === m.id ? m.color + '18' : 'var(--bg)',
                    display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 6, fontFamily: 'var(--font)',
                    transition: 'opacity 0.2s', position: 'relative'
                  }} disabled={isDisabled}>
                    <span style={{ fontSize: 24 }}>{m.icon}</span>
                    <span style={{ fontSize: 13, fontWeight: 800, color: payMethod === m.id ? m.color : 'var(--text2)' }}>{displayLabel}</span>
                    {m.id === 'credit' && balance !== 0 && (
                      <div style={{ 
                        position: 'absolute', top: -8, right: -4, 
                        background: hasStoreCredit ? 'var(--green)' : 'var(--red)', 
                        color: '#fff', fontSize: 9, fontWeight: 900, 
                        padding: '2px 6px', borderRadius: 6, boxShadow: '0 4px 10px rgba(0,0,0,0.2)' 
                      }}>
                        {hasStoreCredit ? `Credit: ${fmt(Math.abs(balance))}` : `Due: ${fmt(balance)}`}
                      </div>
                    )}
                  </button>
                )
              })}
            </div>
            {['upi', 'bank', 'cheque'].includes(payMethod) && (
              <div style={{ marginBottom: 16 }}>
                <Input label="Ref / UTR / Cheque No." value={refNum} onChange={e => setRefNum(e.target.value)} placeholder="Enter details..." />
              </div>
            )}
            {payMethod === 'cash' && (
              <div style={{ marginBottom: 20 }}>
                <Input label="Cash Received" value={cashGivenInput} onChange={e => setCashGivenInput(e.target.value)} type="number" placeholder="₹0.00" />
                {cashGiven > 0 && changeDue >= 0 && (
                  <div style={{ marginTop: 10, padding: 12, background: 'var(--bg3)', borderRadius: 10, display: 'flex', justifyContent: 'space-between' }}>
                    <span style={{ fontWeight: 600 }}>Change Due</span>
                    <span style={{ fontWeight: 800, color: 'var(--green)' }}>{fmt(changeDue)}</span>
                  </div>
                )}
              </div>
            )}
            <Btn block size="lg" onClick={() => onUpdate({ splitPayments: [{ method: payMethod, amount: total, reference_number: refNum }] })} variant="outline" style={{ borderStyle: 'dashed', marginBottom: 20 }}>
              ➕ Mix / Split Payment
            </Btn>
          </>
        ) : (
          /* Split Mode */
          <div style={{ marginBottom: 20 }}>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: 16, border: '1px solid var(--border)', marginBottom: 12 }}>
              <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 14, borderBottom: '1px solid var(--border)', paddingBottom: 8 }}>
                <span style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)' }}>Method</span>
                <span style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)' }}>Amount</span>
              </div>
              <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                {splitPayments.map((p, idx) => (
                  <div key={idx} style={{ display: 'flex', gap: 10, alignItems: 'center' }}>
                    <select value={p.method} onChange={e => {
                      const next = [...splitPayments]; next[idx].method = e.target.value; onUpdate({ splitPayments: next })
                    }} style={{ flex: 1, padding: '8px 10px', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 8, color: 'var(--ink)', fontSize: 13, fontWeight: 700 }}>
                      <option value="cash">💵 Cash</option>
                      <option value="upi">📱 UPI</option>
                      <option value="bank">🏦 Bank</option>
                      <option value="cheque">🎫 Cheque</option>
                      <option value="credit" disabled={loyaltyMode === 'earn' || loyaltyMode === 'points' || loyaltyMode === 'instant'}>📋 Store Credit / Credit</option>
                    </select>
                    <input type="number" value={p.amount} onChange={e => {
                      const next = [...splitPayments]; next[idx].amount = parseFloat(e.target.value) || 0; onUpdate({ splitPayments: next })
                    }} style={{ width: 100, padding: '8px', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 8, textAlign: 'right', fontWeight: 800, color: 'var(--ink)' }} />
                    <button onClick={() => {
                      const next = splitPayments.filter((_, i) => i !== idx)
                      onUpdate({ splitPayments: next.length === 0 ? [] : next })
                    }} style={{ color: 'var(--red)', background: 'none', border: 'none', fontSize: 18, cursor: 'pointer' }}>✕</button>
                  </div>
                ))}
              </div>
              <Btn block size="sm" variant="ghost" style={{ marginTop: 12, border: '1.5px dashed var(--border)' }} 
                   onClick={() => {
                     const sum = splitPayments.reduce((s, p) => s + p.amount, 0)
                     const rem = Math.max(0, total - sum)
                     onUpdate({ splitPayments: [...splitPayments, { method: 'cash', amount: rem }] })
                   }}>
                + Add Another Method
              </Btn>
            </div>
            <div style={{ display: 'flex', justifyContent: 'space-between', padding: '0 8px', marginBottom: 16 }}>
              <span style={{ color: 'var(--text2)', fontWeight: 600 }}>Total Paid: {fmt(splitPayments.reduce((s,p)=>s+p.amount, 0))}</span>
              <span style={{ fontWeight: 800, color: Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) < 0.01 ? 'var(--green)' : 'var(--red)' }}>
                {Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) < 0.01 ? '✓ Matches' : `Remaining: ${fmt(total - splitPayments.reduce((s,p)=>s+p.amount, 0))}`}
              </span>
            </div>
            <Btn block variant="outline" onClick={() => onUpdate({ splitPayments: [] })}>Back to Single Mode</Btn>
          </div>
        )}

        {/* Loyalty Warning */}
        {(loyaltyMode !== 'none' || pointsUsed > 0 || manualDiscount > 0 || splitPayments.length > 0 || payMethod === 'credit') && (
          <div style={{ fontSize: 11, color: 'var(--amber)', textAlign: 'center', marginBottom: 16, fontWeight: 700, padding: '8px', background: 'var(--amber-bg)', borderRadius: 8 }}>
            ⚠ Loyalty reward points are disabled for Mixed or Credit payments.
          </div>
        )}

        <Btn block size="lg" disabled={saving || (splitPayments.length > 0 && Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) > 0.01) || (splitPayments.length === 0 && payMethod === 'cash' && cashGiven < total)} 
             onClick={confirmBill}>
          {saving ? 'Processing...' : (bill.isEditParams ? `Update · ${fmt(total)}` : `Confirm · ${fmt(total)}`)}
        </Btn>
      </Modal>
    </div>
  )
}

// ─────────────────────────────────────────────────────────────
// Billing root — reads from context (tabs survive navigation)
// ─────────────────────────────────────────────────────────────
export default function Billing() {
  const location = useLocation()
  const navigate = useNavigate()
  const { tabs, activeTab, activeTabId, scanKeyVal, switchTab, addTab, closeTab, updateTab, setTabs } = useBilling()
  const [customers, setCustomers] = useState([])
  const [promo, setPromo] = useState(null)

  useEffect(() => {
    supabase.from('promo_settings').select('*').single().then(({ data }) => setPromo(data))
  }, [])

  useEffect(() => {
    let sub;
    async function init() {
      const { data } = await supabase.from('customers').select('id,name,phone,balance,credit_limit,loyalty_points,loyalty_points_expiry').eq('is_active', true)
      const now = new Date()
      const custData = (data || []).map(c => {
        if (c.loyalty_points_expiry && new Date(c.loyalty_points_expiry) < now) {
          return { ...c, loyalty_points: 0 }
        }
        return c
      })
      setCustomers(custData)

      // ── Multi-user sync (Realtime) ───────────
      sub = supabase.channel('billing_sync')
        .on('postgres_changes', { event: '*', schema: 'public', table: 'customers' }, payload => {
          if (payload.eventType === 'INSERT') {
            setCustomers(prev => [...prev, payload.new].sort((a,b) => a.name.localeCompare(b.name)))
          } else if (payload.eventType === 'UPDATE') {
            setCustomers(prev => prev.map(c => c.id === payload.new.id ? { ...c, ...payload.new } : c))
          } else if (payload.eventType === 'DELETE') {
            setCustomers(prev => prev.filter(c => c.id !== payload.old.id))
          }
        })
        .subscribe()
 
      // ── Handle "Copy Bill" from /bills (Redraft) ──
      const copyBill = location.state?.copyBill
      if (copyBill) {
        // Clear state immediately so it doesn't re-trigger on React double-renders/refreshes
        window.history.replaceState({}, document.title)
        
        try {
          const b = copyBill
          const customer = custData.find(c => c.id === b.customer_id) || { id: 1, name: 'Walk-in Customer' }
          
          if (b.items?.length > 0) {
            const pIds = b.items.map(i => i.product_id)
            const { data: pData } = await supabase.from('products')
              .select('id, name, brand, base_unit, base_price, barcode, discount_ineligible, unit_conversions(sale_unit, base_unit_qty), product_price_tiers(id, min_base_qty, price_per_base_unit, label)')
              .in('id', pIds)
            
            const resolvedItems = b.items.map(i => {
              const product = pData?.find(p => p.id === i.product_id)
              if (!product) return null
              const r = resolvePrice(product, i.sale_unit, i.qty)
              return {
                _uid: `${Date.now()}-${Math.random()}`,
                product_id: product.id, product_name: product.name, brand: product.brand,
                sale_unit: i.sale_unit, base_unit: product.base_unit, qty: i.qty, bpq: r.bpq,
                unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier,
                base_units: i.qty * r.bpq, line_total: parseFloat((r.unitPrice * i.qty).toFixed(2)),
                _product: product,
              }
            }).filter(Boolean)

            if (resolvedItems.length > 0) {
              setTabs(prev => {
                // 1. Check if we already have a tab for this specific redraft (deduplication)
                const existing = prev.find(t => t.replacesBillId === b.id)
                if (existing) {
                  setTimeout(() => switchTab(existing.id), 10)
                  return prev
                }

                const label = `🔄 Redraft ${b.bill_number}`
                const redraftData = {
                  label, items: resolvedItems, customer,
                  discount: 0, payMethod: 'cash', done: null,
                  replacesBillId: b.id, replacesBillNumber: b.bill_number,
                  replacesBillCash: (b.payments || []).filter(p => p.method === 'cash').reduce((s, p) => s + (parseFloat(p.amount) || 0), 0) || 0
                }

                // 2. Consume current empty tab if possible
                const activeTab = prev.find(t => t.id === activeTabId)
                const isEmpty = activeTab && activeTab.items.length === 0 && !activeTab.done && activeTab.customer.id === 1
                
                if (isEmpty) {
                  return prev.map(t => t.id === activeTabId ? { ...t, ...redraftData } : t)
                } else {
                  let _seq = Math.max(0, ...prev.map(t => t.id)) + 1
                  setTimeout(() => switchTab(_seq), 10)
                  return [...prev, { id: _seq, ...redraftData }]
                }
              })
            }
          }
        } catch (e) { console.error('Failed to redraft bill', e) }
      }

      const draftStr = localStorage.getItem('shopos_draft_quote')
      if (draftStr) {
        localStorage.removeItem('shopos_draft_quote')
        try {
          const draft = JSON.parse(draftStr)
          const customer = custData.find(c => c.id === draft.customer_id) || { id: 1, name: 'Walk-in Customer' }
          
          if (draft.items?.length > 0) {
            const pIds = draft.items.map(i => i.product_id)
            const { data: pData } = await supabase.from('products')
              .select('id, name, brand, base_unit, base_price, barcode, discount_ineligible, unit_conversions(sale_unit, base_unit_qty), product_price_tiers(id, min_base_qty, price_per_base_unit, label)')
              .in('id', pIds)
            
            const resolvedItems = draft.items.map(i => {
              const product = pData?.find(p => p.id === i.product_id)
              if (!product) return null
              const r = resolvePrice(product, i.sale_unit, i.qty)
              return {
                _uid: `${Date.now()}-${Math.random()}`,
                product_id: product.id, product_name: product.name, brand: product.brand,
                sale_unit: i.sale_unit, base_unit: product.base_unit, qty: i.qty, bpq: r.bpq,
                unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier,
                base_units: i.qty * r.bpq, line_total: parseFloat((r.unitPrice * i.qty).toFixed(2)),
                _product: product,
              }
            }).filter(Boolean)

            if (resolvedItems.length > 0) {
              setTabs(prev => {
                const currentTab = prev.find(t => t.id === activeTabId)
                const isEmpty = currentTab && currentTab.items.length === 0 && !currentTab.done && currentTab.customer.id === 1
                const label = `Qt ${draft.quotation_id}`
                if (isEmpty) {
                  return prev.map(t => t.id === activeTabId ? {
                    ...t, items: resolvedItems, customer, 
                    quotation_id: draft.quotation_id,
                    bill_id: draft.bill_id, bill_number: draft.bill_number,
                    payMethod: draft.payMethod || 'cash', label
                  } : t)
                } else {
                  let _seq = Math.max(...prev.map(t => t.id)) + 1
                  setTimeout(() => switchTab(_seq), 10)
                  return [...prev, {
                    id: _seq, label, items: resolvedItems, customer,
                    discount: 0, payMethod: draft.payMethod || 'cash', done: null, 
                    quotation_id: draft.quotation_id, isEditParams: draft.isEditParams,
                    bill_id: draft.bill_id, bill_number: draft.bill_number,
                  }]
                }
              })
            }
          }
        } catch (e) { console.error('Failed to parse quote draft', e) }
      }
    }
    init()
    return () => { if (sub) supabase.removeChannel(sub) }
  }, [])

  useEffect(() => {
    if (!customers.length) return
    setTabs(prev => {
      let changed = false
      const next = prev.map(tab => {
        if (tab.customer.id === 1 || tab.done) return tab // walk-in or complete
        const fresh = customers.find(c => c.id === tab.customer.id)
        if (fresh && (
          fresh.loyalty_points !== tab.customer.loyalty_points ||
          fresh.balance !== tab.customer.balance ||
          fresh.credit_limit !== tab.customer.credit_limit ||
          fresh.name !== tab.customer.name
        )) {
          changed = true
          return { ...tab, customer: { ...tab.customer, ...fresh } }
        }
        return tab
      })
      return changed ? next : prev
    })
  }, [customers])

  function onComplete(tabId, result) {
    supabase.from('customers').select('id,name,phone,balance,credit_limit,loyalty_points,loyalty_points_expiry').eq('is_active', true)
      .then(({ data }) => {
        const now = new Date()
        setCustomers((data || []).map(c => (c.loyalty_points_expiry && new Date(c.loyalty_points_expiry) < now) ? { ...c, loyalty_points: 0 } : c))
      })

    toast.success(result?.isEdit
      ? `Bill updated: ${result?.bill?.bill_number || ''}`.trim()
      : `Bill saved: ${result?.bill?.bill_number || ''}`.trim(),
      { duration: 1200 }
    )

    setTabs(prev => prev.map(t => {
      if (t.id !== tabId) return t
      return { id: t.id, label: 'New Bill', ...freshBillState() }
    }))

    // Force scan/search bar to refocus for quick next-bill entry.
    switchTab(tabId)
  }

  function handleCloseTab(tabId) {
    if (tabs.length === 1) { toast('Keep at least one bill open'); return }
    const tab = tabs.find(t => t.id === tabId)
    if (tab && !tab.done && (tab.items?.length || 0) > 0) {
      if (!window.confirm(`This bill has ${tab.items.length} item(s). Close without saving?`)) return
    }
    closeTab(tabId)
  }

  function tabLabel(tab) {
    if (tab.done) return tab.label
    const base = tab.label || 'New Bill'
    const count = tab.items?.length || 0
    return count > 0 ? `${base} (${count})` : base
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', height: '100vh', overflow: 'hidden' }}>

      {/* ── TOP: dark bar with tabs + scan input ── */}
      <div style={{ background: 'var(--ink)', borderBottom: '2px solid #000', flexShrink: 0 }}>

        {/* Tab strip */}
        <div style={{ display: 'flex', alignItems: 'center', padding: '6px 16px 0', gap: 2, overflowX: 'auto' }}>
          {tabs.map(tab => {
            const isActive = tab.id === activeTabId
            const hasItems = (tab.items?.length || 0) > 0 && !tab.done
            return (
              <div key={tab.id} onClick={() => switchTab(tab.id)} style={{
                display: 'flex', alignItems: 'center', gap: 6, padding: '6px 14px 8px',
                borderRadius: '8px 8px 0 0', cursor: 'pointer', userSelect: 'none',
                background: isActive ? 'rgba(255,255,255,0.12)' : 'transparent',
                borderBottom: isActive ? '3px solid var(--accent)' : '3px solid transparent',
                fontSize: 13, fontWeight: isActive ? 800 : 600,
                color: isActive ? '#fff' : 'rgba(255,255,255,0.45)',
                whiteSpace: 'nowrap', transition: 'all 0.12s', fontFamily: 'var(--font)',
              }}>
                {hasItems && <span style={{ width: 6, height: 6, borderRadius: '50%', background: 'var(--accent)', flexShrink: 0 }} />}
                {tab.done && <span style={{ fontSize: 10 }}>✅</span>}
                <span>{tabLabel(tab)}</span>
                {tabs.length > 1 && (
                  <button onClick={e => { e.stopPropagation(); handleCloseTab(tab.id) }}
                    style={{ background: 'none', border: 'none', cursor: 'pointer', color: 'rgba(255,255,255,0.4)', fontSize: 13, padding: '1px 3px', borderRadius: 4, marginLeft: 2, lineHeight: 1 }}>✕</button>
                )}
              </div>
            )
          })}
          <button onClick={addTab} title="New bill tab"
            style={{ width: 28, height: 28, borderRadius: 7, border: '1.5px dashed rgba(255,255,255,0.3)', background: 'transparent', cursor: 'pointer', color: 'rgba(255,255,255,0.4)', fontSize: 18, fontWeight: 700, display: 'flex', alignItems: 'center', justifyContent: 'center', marginLeft: 4, flexShrink: 0 }}
            onMouseEnter={e => { e.currentTarget.style.borderColor = 'var(--accent)'; e.currentTarget.style.color = 'var(--accent)' }}
            onMouseLeave={e => { e.currentTarget.style.borderColor = 'rgba(255,255,255,0.3)'; e.currentTarget.style.color = 'rgba(255,255,255,0.4)' }}
          >+</button>
          <span style={{ marginLeft: 'auto', fontSize: 11, color: 'rgba(255,255,255,0.3)', fontWeight: 600, flexShrink: 0, padding: '0 4px' }}>
            {tabs.length} bill{tabs.length > 1 ? 's' : ''} open
          </span>
        </div>

        {/* Full-width scan bar */}
        {!activeTab?.done && (
          <div style={{ padding: '10px 18px 14px', display: 'flex', alignItems: 'center', gap: 16 }}>
            <span style={{ fontWeight: 800, fontSize: 14, color: 'rgba(255,255,255,0.6)', whiteSpace: 'nowrap' }}>New Bill</span>
            <ScanSearchBar
              scanKey={scanKeyVal}
              onAddProduct={(product, unit, qty) => {
                if (!activeTab) return
                // Loose items (different prices) always get their own line
                const isLoose = !!product._loosePrice
                const existing = isLoose ? -1 : activeTab.items.findIndex(i => i.product_id === product.id && i.sale_unit === unit)
                let newItems
                if (existing >= 0) {
                  const newQty = activeTab.items[existing].qty + qty
                  const r2 = resolvePrice(product, unit, newQty)
                  newItems = activeTab.items.map((item, idx) => idx === existing ? {
                    ...item, qty: newQty, unit_price: r2.unitPrice, price_per_base: r2.pricePerBase,
                    tier: r2.tier, base_units: newQty * r2.bpq, line_total: parseFloat((r2.unitPrice * newQty).toFixed(2)),
                  } : item)
                } else {
                  const r = resolvePrice(product, unit, qty)
                  newItems = [...activeTab.items, {
                    _uid: `${Date.now()}-${Math.random()}`, product_id: product.id,
                    product_name: isLoose ? `Loose Item ₹${product._loosePrice}` : product.name,
                    brand: product.brand,
                    sale_unit: unit, base_unit: product.base_unit, qty, bpq: r.bpq,
                    unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier,
                    base_units: qty * r.bpq, line_total: parseFloat((r.unitPrice * qty).toFixed(2)),
                    _product: product, _loosePrice: product._loosePrice,
                  }]
                }
                updateTab(activeTab.id, { items: newItems })
                toast.success(`${product.name} added`, { duration: 900 })
              }}
            />
          </div>
        )}
        {activeTab?.done && (
          <div style={{ padding: '14px 18px', color: 'rgba(255,255,255,0.5)', fontWeight: 600, fontSize: 14 }}>
            Bill complete — open a new tab or click "New Bill"
          </div>
        )}
      </div>

      {/* ── Bill content ── */}
      <div style={{ flex: 1, display: 'flex', overflow: 'hidden' }}>
        {tabs.map(tab => (
          <div key={tab.id} style={{ display: tab.id === activeTabId ? 'flex' : 'none', flex: 1, overflow: 'hidden' }}>
            <SingleBill
              bill={tab}
              customers={customers}
              promo={promo}
              onUpdate={patch => updateTab(tab.id, patch)}
              onComplete={result => onComplete(tab.id, result)}
            />
          </div>
        ))}
      </div>
    </div>
  )
}
