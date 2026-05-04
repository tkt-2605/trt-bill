import { useState, useEffect, useRef, useCallback } from 'react'
import { supabase } from '../lib/supabase'
import { printThermalRaw, printInkjet } from '../lib/print'
import { buildBillOfSupplyHtml } from '../lib/billTemplates'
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

// Split a tax-inclusive line_total into atomic CGST + SGST (intra-state).
// Retail prices in India are conventionally displayed tax-inclusive, so we
// treat line_total as inclusive of GST and back-derive the taxable base.
// Returns 0% on every field if the product carries no tax_rate.
function splitGst(lineTotal, taxRate) {
  const total = parseFloat(lineTotal || 0)
  const rate  = parseFloat(taxRate || 0)
  if (!rate || rate <= 0) {
    return { taxable_value: parseFloat(total.toFixed(2)), cgst_rate: 0, cgst_amount: 0, sgst_rate: 0, sgst_amount: 0 }
  }
  const halfRate = rate / 2
  const taxable  = total / (1 + rate / 100)
  const cgst     = taxable * halfRate / 100
  const sgst     = taxable * halfRate / 100
  return {
    taxable_value: parseFloat(taxable.toFixed(2)),
    cgst_rate:     halfRate,
    cgst_amount:   parseFloat(cgst.toFixed(2)),
    sgst_rate:     halfRate,
    sgst_amount:   parseFloat(sgst.toFixed(2)),
  }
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
  const raw = buildRawReceipt(opts)
  await printThermalRaw(raw, printerName)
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
// ─────────────────────────────────────────────────────────────
const LOOSE_RE = /^[Ll](\d+(?:\.\d{1,2})?)$/

// ─────────────────────────────────────────────────────────────
// ScanSearchBar — live suggestions, all matches always shown
// ─────────────────────────────────────────────────────────────
function ScanSearchBar({ onAddProduct, scanKey }) {
  const inputRef    = useRef(null)
  const dropRef     = useRef(null)
  const debounceRef = useRef(null)
  
  const onAddRef    = useRef(onAddProduct)
  useEffect(() => { onAddRef.current = onAddProduct }, [onAddProduct])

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
        .select(`id, name, brand, base_unit, base_price, barcode, hsn_code, tax_rate, discount_ineligible,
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
    onAddRef.current(
      { ...looseProduct, base_price: price, product_price_tiers: [], _loosePrice: price },
      looseProduct.base_unit,
      1
    )
    return true
  }

  const PRODUCT_SELECT = `id, name, brand, base_unit, base_price, barcode, hsn_code, tax_rate, discount_ineligible, return_ineligible, is_stock_tracked,
               unit_conversions(sale_unit, base_unit_qty),
               product_price_tiers(id, min_base_qty, price_per_base_unit, label)`

  const doSearch = useCallback(async (text) => {
    const q = text.trim()
    if (!q) { setSuggestions([]); setOpen(false); return }

    if (tryLooseScan(q)) { setValue(''); setSuggestions([]); setOpen(false); return }

    setLoading(true)
    // Always return ALL matches for both barcode and name/brand
    // Sanitize query to prevent PostgREST filter injection
    const safe = q.replace(/[,()]/g, '')
    const { data } = await supabase
      .from('products')
      .select(PRODUCT_SELECT)
      .eq('is_active', true)
      .or(`barcode.eq.${safe},name.ilike.%${safe}%,brand.ilike.%${safe}%`)
      .limit(10)
    setLoading(false)
    const results = (data || []).filter(p => p.barcode !== 'LOOSE-ITEM-SYS')
    setSuggestions(results)
    setOpen(results.length > 0)
    setActiveIdx(-1)
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [looseProduct])

  // Scanner-optimized: exact barcode match first, then name/brand fallback
  async function handleScan(text) {
    const safe = text.replace(/[,()]/g, '')
    setLoading(true)

    // Step 1: exact barcode match
    const { data: barcodeHits } = await supabase
      .from('products')
      .select(PRODUCT_SELECT)
      .eq('is_active', true)
      .eq('barcode', safe)

    const exactMatches = (barcodeHits || []).filter(p => p.barcode !== 'LOOSE-ITEM-SYS')

    // Single barcode match → auto-add (fast scanner flow)
    if (exactMatches.length === 1) {
      setLoading(false)
      pickProduct(exactMatches[0])
      return
    }

    // Multiple products share this barcode → show picker dropdown
    if (exactMatches.length > 1) {
      setLoading(false)
      setSuggestions(exactMatches)
      setOpen(true)
      setActiveIdx(0) // pre-select first for quick arrow-key pick
      return
    }

    // No barcode match → fall back to name/brand search
    setLoading(false)
    doSearch(text)
  }

  const handleChange = (e) => {
    const text = e.target.value
    setValue(text)
    clearTimeout(debounceRef.current)
    if (!text.trim()) { setSuggestions([]); setOpen(false); return }
    debounceRef.current = setTimeout(() => doSearch(text), 180)
  }

  const pickProduct = (product) => {
    onAddRef.current(product, product.base_unit, 1)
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
      if (tryLooseScan(value)) { setValue(''); setSuggestions([]); setOpen(false); return }
      if (activeIdx >= 0 && suggestions[activeIdx]) pickProduct(suggestions[activeIdx])
      else if (suggestions.length === 1) pickProduct(suggestions[0])
      else if (value.trim()) { clearTimeout(debounceRef.current); handleScan(value.trim()) }
    }
    else if (e.key === 'Escape') setOpen(false)
  }

  return (
    <div style={{ position: 'relative', flex: 1 }}>
      <div style={{ position: 'relative' }}>
        <span style={{ position: 'absolute', left: 16, top: '50%', transform: 'translateY(-50%)', fontSize: 16, pointerEvents: 'none', color: 'var(--text3)' }}>🔍</span>
        <input
          ref={inputRef}
          value={value}
          onChange={handleChange}
          onKeyDown={handleKeyDown}
          onFocus={() => { if (suggestions.length) setOpen(true) }}
          placeholder="Scan barcode or type product name..."
          autoComplete="off"
          style={{
            width: '100%', padding: '12px 40px 12px 42px',
            background: 'var(--bg)', border: '1px solid var(--border)',
            borderRadius: 8, color: 'var(--text)', fontSize: 15,
            fontFamily: 'var(--font)', fontWeight: 500, outline: 'none',
            boxSizing: 'border-box', boxShadow: 'inset 0 1px 3px rgba(0,0,0,0.03)',
            transition: 'border-color 0.15s, box-shadow 0.15s'
          }}
          onFocusCapture={e => { e.target.style.borderColor = 'var(--accent)'; e.target.style.boxShadow = '0 0 0 3px color-mix(in srgb, var(--accent) 15%, transparent)' }}
          onBlurCapture={e => { e.target.style.borderColor = 'var(--border)'; e.target.style.boxShadow = 'inset 0 1px 3px rgba(0,0,0,0.03)' }}
        />
        <div style={{ position: 'absolute', right: 12, top: '50%', transform: 'translateY(-50%)', pointerEvents: 'none' }}>
          {loading ? <Spinner size={16} color="var(--accent)" />
            : <kbd style={{ fontSize: 11, background: 'var(--bg2)', color: 'var(--text3)', border: '1px solid var(--border)', padding: '2px 6px', borderRadius: 4, fontWeight: 600, fontFamily: 'var(--mono)' }}>↵</kbd>}
        </div>
      </div>

      {open && suggestions.length > 0 && (
        <div ref={dropRef} style={{
          position: 'absolute', top: 'calc(100% + 8px)', left: 0, right: 0, zIndex: 9999,
          background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 10, overflow: 'hidden',
          boxShadow: '0 10px 40px rgba(0,0,0,0.12)',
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
function SingleBill({ bill, customers, promo, onUpdate, onComplete, scanKeyVal }) {
  const { user, registerName } = useAuth()
  const [customerModal, setCustomerModal] = useState(false)
  const [payModal, setPayModal]           = useState(false)
  const [saving, setSaving]               = useState(false)
  const [custSearch, setCustSearch]       = useState('')
  const [refNum, setRefNum]               = useState('')
  const [cashGivenInput, setCashGivenInput] = useState('')
  const [monthSpend, setMonthSpend]       = useState(0)
  const [discountType, setDiscountType]   = useState('flat') // 'flat' | 'percent'
  const [billPrintMode, setBillPrintMode] = useState('thermal') // 'thermal' | 'a4'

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
    onUpdate(prevTab => {
      const items = prevTab.items || []
      let newItems

      if (product._loosePrice) {
        const existing = items.findIndex(i => i._product && i._product._loosePrice)
        if (existing >= 0) {
          const oldSum = items[existing]._product._loosePrice
          const newSum = oldSum + product._loosePrice
          const mergedProduct = { ...product, base_price: newSum, _loosePrice: newSum }
          const r = resolvePrice(mergedProduct, saleUnit, 1)
          newItems = items.map((item, idx) => idx === existing ? {
            ...item, 
            unit_price: r.unitPrice, 
            price_per_base: r.pricePerBase, 
            tier: r.tier, 
            line_total: parseFloat(r.unitPrice.toFixed(2)),
            _product: mergedProduct
          } : item)
          return { items: newItems }
        }
      }

      const existing = items.findIndex(i => i.product_id === product.id && i.sale_unit === saleUnit)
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
      return { items: newItems }
    })
    toast.success(`${product.name} added`, { duration: 900 })
  }

  function updateQty(uid, qty) {
    if (qty <= 0) {
      onUpdate(prev => ({ items: (prev.items || []).filter(i => i._uid !== uid) }))
      return
    }
    onUpdate(prev => ({
      items: (prev.items || []).map(item => {
        if (item._uid !== uid) return item
        const r = resolvePrice(item._product, item.sale_unit, qty)
        return { ...item, qty, unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier, bpq: r.bpq, base_units: qty * r.bpq, line_total: parseFloat((r.unitPrice * qty).toFixed(2)) }
      })
    }))
  }

  function changeUnit(uid, newUnit) {
    onUpdate(prev => ({
      items: (prev.items || []).map(item => {
        if (item._uid !== uid) return item
        const r = resolvePrice(item._product, newUnit, item.qty)
        return { ...item, sale_unit: newUnit, unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier, bpq: r.bpq, base_units: item.qty * r.bpq, line_total: parseFloat((r.unitPrice * item.qty).toFixed(2)) }
      })
    }))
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
        // Each item carries its own atomic CGST/SGST split derived from
        // products.tax_rate / 2 — matches the new bill_items columns added
        // in PATCH_v3_18. line_total is the customer-facing tax-inclusive
        // amount (unchanged); taxable_value is the back-derived ex-tax base.
        items: items.map(i => {
          const taxRate = parseFloat(i._product?.tax_rate || 0)
          const split   = splitGst(i.line_total, taxRate)
          return {
            product_id:    i.product_id,
            sale_unit:     i.sale_unit,
            qty:           i.qty,
            base_units:    i.base_units,
            unit_price:    i.unit_price,
            price_per_base:i.price_per_base,
            tier_id:       i.tier?.id?.toString() || '',
            tier_label:    i.tier?.label || '',
            line_total:    i.line_total,
            taxable_value: split.taxable_value,
            cgst_rate:     split.cgst_rate,
            cgst_amount:   split.cgst_amount,
            sgst_rate:     split.sgst_rate,
            sgst_amount:   split.sgst_amount,
          }
        }),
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
              p_register_name: registerName || 'Main Register',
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
          // Enrich cart items with HSN + per-line CGST/SGST so the Tax
          // Invoice template prints the legal split correctly.
          const printItems = items.map(i => {
            const taxRate = parseFloat(i._product?.tax_rate || 0)
            const split   = splitGst(i.line_total, taxRate)
            return {
              ...i,
              hsn_code:      i._product?.hsn_code || '',
              tax_rate:      taxRate,
              taxable_value: split.taxable_value,
              cgst_rate:     split.cgst_rate,
              cgst_amount:   split.cgst_amount,
              sgst_rate:     split.sgst_rate,
              sgst_amount:   split.sgst_amount,
            }
          })
          const printData = {
            billNumber: result.bill_number,
            customerName: customer.name,
            customerPhone: customer.phone,
            items: printItems,
            subtotal,
            discount: discountCapped,
            total,
            payMethod,
            cashGiven,
            changeDue,
            payments: finalPayments,
            printedAt: new Date().toISOString(),
            loyaltyBalance: Math.max(0, (customer.loyalty_points || 0) - pointsUsed),
            loyaltyEarned: result.points_added || 0,
          }
          if (billPrintMode === 'a4') {
            const html = buildBillOfSupplyHtml(printData)
            await printInkjet(html)
          } else {
            await printThermalReceipt(printData, promo?.thermal_printer_name || null)
          }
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
        <div style={{ textAlign: 'center', maxWidth: 400, width: '100%' }}>
          <div style={{ fontSize: 52, marginBottom: 16 }}>✅</div>
          <h2 style={{ fontSize: 24, fontWeight: 700, color: 'var(--text)', margin: '0 0 4px 0' }}>{done.isEdit ? 'Bill Updated' : 'Payment Complete'}</h2>
          <div style={{ fontFamily: 'var(--mono)', color: 'var(--text3)', fontSize: 13, marginBottom: 28 }}>{done.bill.bill_number}</div>
          
          <div style={{ background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 12, padding: 20, marginBottom: 24, textAlign: 'left', boxShadow: '0 4px 12px rgba(0,0,0,0.05)' }}>
            <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 12, letterSpacing: 0.5 }}>Receipt Summary</div>
            {done.items.map((item, i) => (
              <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: i < done.items.length - 1 ? '1px dashed var(--border)' : 'none', fontSize: 13, fontWeight: 500, color: 'var(--text2)' }}>
                <span>{item.product_name} <span style={{ opacity: 0.6 }}>× {item.qty} {item.sale_unit}</span></span>
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 600, color: 'var(--text)' }}>{fmt(item.line_total)}</span>
              </div>
            ))}
            <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 12, paddingTop: 12, borderTop: '1px solid var(--border)', fontSize: 15, fontWeight: 700, color: 'var(--text)' }}>
              <span>Total Processed</span><span style={{ color: 'var(--green)', fontFamily: 'var(--mono)' }}>{fmt(done.total)}</span>
            </div>
          </div>
          <div style={{ display: 'flex', gap: 12, justifyContent: 'center' }}>
            <Btn onClick={() => onUpdate({ ...freshBillState(), label: 'New Bill' })} size="md" variant="primary" style={{ flex: 1 }}>Start New Bill</Btn>
            <Btn onClick={() => window.open('/bills', '_blank')} size="md" variant="ghost" style={{ flex: 1 }}>View History</Btn>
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
        
        {/* Search Bar specific to this tab */}
        <div style={{ padding: '12px 16px', background: 'var(--bg)', borderBottom: '1px solid var(--border)', flexShrink: 0 }}>
          <ScanSearchBar
            scanKey={scanKeyVal}
            onAddProduct={(product, unit, qty) => {
              const isLoose = !!product._loosePrice
              const existing = isLoose 
                ? items.findIndex(i => !!i._loosePrice)
                : items.findIndex(i => i.product_id === product.id && i.sale_unit === unit && !i._loosePrice)
              let newItems
              if (existing >= 0) {
                if (isLoose) {
                  const ex = items[existing]
                  const newLoose = ex._loosePrice + product._loosePrice
                  newItems = items.map((item, idx) => idx === existing ? {
                    ...item,
                    _loosePrice: newLoose,
                    unit_price: newLoose,
                    price_per_base: newLoose,
                    line_total: parseFloat(newLoose.toFixed(2)),
                    product_name: 'Loose Item',
                    _product: { ...item._product, base_price: newLoose, _loosePrice: newLoose }
                  } : item)
                } else {
                  const newQty = items[existing].qty + qty
                  const r2 = resolvePrice(product, unit, newQty)
                  newItems = items.map((item, idx) => idx === existing ? {
                    ...item, qty: newQty, unit_price: r2.unitPrice, price_per_base: r2.pricePerBase,
                    tier: r2.tier, base_units: newQty * r2.bpq, line_total: parseFloat((r2.unitPrice * newQty).toFixed(2)),
                  } : item)
                }
              } else {
                const r = resolvePrice(product, unit, qty)
                newItems = [...items, {
                  _uid: `${Date.now()}-${Math.random()}`, product_id: product.id,
                  product_name: isLoose ? 'Loose Item' : product.name,
                  brand: product.brand,
                  sale_unit: unit, base_unit: product.base_unit, qty, bpq: r.bpq,
                  unit_price: r.unitPrice, price_per_base: r.pricePerBase, tier: r.tier,
                  base_units: qty * r.bpq, line_total: parseFloat((r.unitPrice * qty).toFixed(2)),
                  _product: product, _loosePrice: product._loosePrice,
                }]
              }
              onUpdate({ items: newItems })
              toast.success(`${product.name} added`, { duration: 900 })
            }}
          />
        </div>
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
              background: 'var(--bg)', borderBottom: '1px solid var(--border)',
              padding: '16px 8px',
              display: 'flex', alignItems: 'center', gap: 16,
            }}>
              <div style={{ flex: 1, minWidth: 0 }}>
                <div style={{ fontWeight: 600, fontSize: 14, color: 'var(--text)', marginBottom: 4 }} className="truncate">{item.product_name}</div>
                <div style={{ fontSize: 12, color: 'var(--text2)', fontWeight: 600, display: 'flex', alignItems: 'center', gap: 6 }}>
                  {item.brand && <span>{item.brand}</span>}
                  {item.brand && <span style={{ opacity: 0.4 }}>|</span>}
                  <span style={{ fontFamily: 'var(--mono)', color: 'var(--text)' }}>{fmt(item.unit_price)}/{item.sale_unit}</span>
                  {item.tier && <Badge color="var(--amber)">{item.tier.label}</Badge>}
                </div>
              </div>
              
              <div style={{ display: 'flex', alignItems: 'center', gap: 4, background: 'var(--bg2)', borderRadius: 8, padding: 4, border: '1px solid var(--border)' }}>
                <button onClick={() => updateQty(item._uid, item.qty - 1)} style={{ width: 28, height: 28, borderRadius: 6, border: 'none', background: 'transparent', cursor: 'pointer', fontSize: 16, color: 'var(--text2)', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>−</button>
                <input
                  type="number" min={1} value={item.qty}
                  onChange={e => { const v = parseInt(e.target.value); if (!isNaN(v) && v > 0) updateQty(item._uid, v) }}
                  onFocus={e => { e.target.style.background = 'var(--bg)'; e.target.select() }}
                  onBlur={e => { e.target.style.background = 'transparent'; const v = parseInt(e.target.value); if (!v || v < 1) updateQty(item._uid, 1) }}
                  style={{ fontFamily: 'var(--mono)', fontWeight: 600, fontSize: 14, width: 40, textAlign: 'center',
                    background: 'transparent', border: 'none',
                    padding: 0, color: 'var(--text)', outline: 'none' }}
                />
                <button onClick={() => updateQty(item._uid, item.qty + 1)} style={{ width: 28, height: 28, borderRadius: 6, border: 'none', background: 'transparent', cursor: 'pointer', fontSize: 16, color: 'var(--text2)', display: 'flex', alignItems: 'center', justifyContent: 'center' }}>+</button>
              </div>

              {item._product?.unit_conversions?.length > 0 && (
                <div style={{ width: 80 }}>
                  <select value={item.sale_unit} onChange={e => changeUnit(item._uid, e.target.value)}
                    style={{ background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 8, padding: '8px 10px', width: '100%', fontSize: 12, fontFamily: 'var(--font)', fontWeight: 500, color: 'var(--text)', cursor: 'pointer', outline: 'none' }}>
                    <option value={item.base_unit}>{item.base_unit}</option>
                    {item._product.unit_conversions.map(u => <option key={u.sale_unit} value={u.sale_unit}>{u.sale_unit}</option>)}
                  </select>
                </div>
              )}
              
              <div style={{ fontFamily: 'var(--mono)', fontWeight: 700, fontSize: 15, width: 90, textAlign: 'right', color: 'var(--text)' }}>
                {fmt(item.line_total)}
              </div>
              <button onClick={() => onUpdate({ items: items.filter(i => i._uid !== item._uid) })}
                style={{ background: 'transparent', border: 'none', width: 28, height: 28, cursor: 'pointer', color: 'var(--text3)', fontSize: 18, display: 'flex', alignItems: 'center', justifyContent: 'center', transition: 'color 0.15s' }}
                onMouseEnter={e => e.currentTarget.style.color = 'var(--red)'}
                onMouseLeave={e => e.currentTarget.style.color = 'var(--text3)'}
              >×</button>
            </div>
          ))}
        </div>
      </div>

      {/* RIGHT — summary */}
      <div style={{ width: 340, display: 'flex', flexDirection: 'column', background: 'var(--bg2)', borderLeft: '1px solid var(--border)', flexShrink: 0 }}>
        {bill.replacesBillId && (
          <div style={{ background: 'var(--amber)', color: '#fff', padding: '10px 18px', fontSize: 13, fontWeight: 700, display: 'flex', alignItems: 'center', gap: 10 }}>
            <span>🔄 REPLACING BILL {bill.replacesBillNumber}</span>
          </div>
        )}
        <div style={{ padding: '16px', borderBottom: '1px solid var(--border)' }}>
          <div style={{ fontSize: 10, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: 0.5, marginBottom: 8 }}>Customer Details</div>
          <button onClick={() => { setCustSearch(''); setCustomerModal(true) }} style={{
            width: '100%', background: 'var(--bg)', border: '1px solid var(--border)',
            borderRadius: 8, padding: '10px 12px', cursor: 'pointer',
            display: 'flex', justifyContent: 'space-between', alignItems: 'center',
            fontFamily: 'var(--font)', color: 'var(--text)', transition: 'all 0.15s'
          }}
            onMouseEnter={e => e.currentTarget.style.borderColor = 'var(--text3)'}
            onMouseLeave={e => e.currentTarget.style.borderColor = 'var(--border)'}
          >
            <span style={{ fontWeight: 600, fontSize: 14 }}>
              <span style={{ marginRight: 6 }}>👤</span>
              {customer.name}
            </span>
            <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
              {customer.loyalty_points > 0 && <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--accent)' }}>⭐ {fmt(customer.loyalty_points)}</span>}
              <span style={{ fontSize: 10, color: 'var(--text3)' }}>change</span>
            </div>
          </button>
          
          {customer.id !== 1 && (
            <div style={{ 
              marginTop: 8, 
              fontSize: 12, 
              fontWeight: 600, 
              padding: '6px 10px', 
              borderRadius: 6,
              background: customer.balance < 0 ? 'var(--blue-bg)' : customer.balance > 0 ? 'var(--amber-bg)' : 'transparent',
              color: customer.balance < 0 ? 'var(--blue)' : customer.balance > 0 ? 'var(--amber)' : 'inherit',
              display: customer.balance !== 0 ? 'block' : 'none'
            }}>
              {customer.balance < 0 ? `Total Store Credit limit: ${fmt(Math.abs(customer.balance))}` : customer.balance > 0 ? `⚠ Outstanding Due: ${fmt(customer.balance)}` : ''}
            </div>
          )}
        </div>

        <div style={{ flex: 1, overflowY: 'auto', padding: '8px 16px' }}>
          {items.length === 0
            ? <div style={{ textAlign: 'center', padding: '28px 0', color: 'var(--text3)', fontSize: 13, fontWeight: 500 }}>No items yet</div>
            : items.map(item => (
              <div key={item._uid} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: '1px dashed var(--border)', fontSize: 13 }}>
                <span style={{ color: 'var(--text2)', fontWeight: 500 }} className="truncate">{item.product_name} <span style={{ opacity: 0.6 }}>×{item.qty}</span></span>
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 600, flexShrink: 0, marginLeft: 10, color: 'var(--text)' }}>{fmt(item.line_total)}</span>
              </div>
            ))
          }
        </div>

        <div style={{ padding: '16px', background: 'var(--bg)', borderTop: '1px solid var(--border)' }}>
          {/* Discount Field */}
          <div style={{ display: 'flex', alignItems: 'center', gap: 10, marginBottom: 12 }}>
            <span style={{ fontSize: 12, fontWeight: 600, color: 'var(--text2)', whiteSpace: 'nowrap' }}>Custom Discount</span>
            <div style={{ display: 'flex', background: 'var(--bg2)', borderRadius: 8, padding: 2, gap: 2, border: '1px solid var(--border)' }}>
              <button 
                onClick={() => setDiscountType('flat')} 
                style={{ padding: '4px 8px', fontSize: 12, fontWeight: 600, borderRadius: 6, border: 'none', background: discountType === 'flat' ? 'var(--accent)' : 'transparent', color: discountType === 'flat' ? '#fff' : 'var(--text2)', cursor: 'pointer' }}
              >₹</button>
              <button 
                onClick={() => setDiscountType('percent')} 
                style={{ padding: '4px 8px', fontSize: 12, fontWeight: 600, borderRadius: 6, border: 'none', background: discountType === 'percent' ? 'var(--accent)' : 'transparent', color: discountType === 'percent' ? '#fff' : 'var(--text2)', cursor: 'pointer' }}
              >%</button>
            </div>
            <input type="number" min={0} value={discount || ''} onChange={e => onUpdate({ discount: e.target.value })} placeholder="0"
              style={{ flex: 1, minWidth: 0, boxSizing: 'border-box', background: 'transparent', border: 'none', borderBottom: '1px solid var(--border)', padding: '6px 4px', fontSize: 14, fontFamily: 'var(--mono)', fontWeight: 600, outline: 'none', color: 'var(--text)' }}
              onFocus={e => e.target.style.borderColor = 'var(--accent)'}
              onBlur={e => e.target.style.borderColor = 'var(--border)'}
            />
          </div>
          
          {/* Loyalty Section */}
          {promo?.is_active && customer.id !== 1 && (
            <div style={{ marginBottom: 16, borderTop: '1px solid var(--border)', paddingTop: 12 }}>
              <div style={{ display:'flex', justifyContent:'space-between', alignItems:'center', marginBottom: 10 }}>
                <span style={{ fontSize:11, fontWeight:700, color:'var(--text3)', textTransform:'uppercase', letterSpacing: 0.5 }}>Reward Program</span>
                {customer.loyalty_points > 0 && (
                  <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                    <span style={{ fontSize: 11, fontWeight: 600, color: 'var(--text2)' }}>Bal: {fmt(customer.loyalty_points)}</span>
                    <input 
                      type="number" min={0} max={customer.loyalty_points} step="any"
                      value={pointsUsedInput} 
                      onChange={e => onUpdate({ pointsUsedInput: e.target.value })}
                      placeholder="Use Pts"
                      style={{ 
                        width: 70, padding: '4px', borderRadius: 6, border: '1px solid var(--border)',
                        background: 'var(--bg2)', color: 'var(--text)', fontSize: 11, fontFamily: 'var(--mono)', fontWeight: 600, outline: 'none'
                      }}
                      onFocus={e => e.target.style.borderColor = 'var(--accent)'}
                      onBlur={e => e.target.style.borderColor = 'var(--border)'}
                    />
                  </div>
                )}
              </div>

              <div style={{ background:'var(--bg2)', borderRadius: 8, padding: 10, marginBottom: 10, border:'1px solid var(--border)' }}>
                <div style={{ display:'flex', justifyContent:'space-between', fontSize:11, fontWeight:600, marginBottom:6 }}>
                  <span style={{ color:'var(--text3)' }}>Eligible Month Spend</span>
                  <span style={{ color: isThresholdMet ? 'var(--green)' : 'var(--text)' }}>{fmt(monthSpend)} / {fmt(promo?.threshold_amount || 0)}</span>
                </div>
                <div style={{ height:4, background:'var(--bg)', borderRadius:2, overflow:'hidden', position:'relative' }}>
                  <div style={{ position:'absolute', left:0, top:0, bottom:0, background: isThresholdMet ? 'var(--green)' : 'var(--accent)', width: `${Math.min(100, (monthSpend / (promo?.threshold_amount || 1)) * 100)}%`, transition:'width 0.3s' }} />
                </div>
              </div>

              {isThresholdMet && (
                <div style={{ display:'grid', gridTemplateColumns:'repeat(3,1fr)', gap: 8 }}>
                  {LOYALTY_MODES.map(m => (
                    <button key={m.id} onClick={() => onUpdate({ loyaltyMode: m.id, ...(m.id === 'none' ? { pointsUsedInput: '' } : {}) })} style={{
                      padding: '8px 4px', borderRadius: 6, cursor: 'pointer', fontSize: 10, fontWeight: 600,
                      border: `1px solid ${loyaltyMode === m.id ? 'var(--accent)' : 'var(--border)'}`,
                      background: loyaltyMode === m.id ? 'var(--bg3)' : 'var(--bg2)',
                      display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 4, fontFamily: 'var(--font)',
                      color: loyaltyMode === m.id ? 'var(--accent)' : 'var(--text2)', transition: 'all 0.15s'
                    }}>
                      <span style={{ fontSize: 14 }}>{m.icon}</span>
                      <span>{m.label}</span>
                    </button>
                  ))}
                </div>
              )}
            </div>
          )}

          <div style={{ marginBottom: 16 }}>
            <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--text2)', marginBottom: 6 }}>
              <span>Subtotal</span><span style={{ fontFamily: 'var(--mono)' }}>{fmt(subtotal)}</span>
            </div>
            {manualDiscount > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, fontWeight: 500, color: 'var(--green)', marginBottom: 6 }}>
                <span>Manual Discount {discountType === 'percent' ? `(+${discount}%)` : ''}</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(manualDiscount)}</span>
              </div>
            )}
            {loyaltyDiscount > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, fontWeight: 500, color: 'var(--accent)', marginBottom: 6 }}>
                <span>Loyalty Discount ({promo?.discount_percent}%)</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(loyaltyDiscount)}</span>
              </div>
            )}
            {pointsUsed > 0 && (
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, fontWeight: 500, color: 'var(--amber)', marginBottom: 6 }}>
                <span>Points Used</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(pointsUsed)}</span>
              </div>
            )}
            <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 18, fontWeight: 700, borderTop: '1px solid var(--border)', paddingTop: 10, marginTop: 6, color: 'var(--text)' }}>
              <span>Total Processed</span>
              <span style={{ fontFamily: 'var(--mono)' }}>{fmt(total)}</span>
            </div>
          </div>
          {/* Print Mode Toggle */}
          <div style={{ display: 'flex', alignItems: 'center', gap: 8, marginBottom: 12 }}>
            <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: 0.5, whiteSpace: 'nowrap' }}>Print</span>
            <div style={{ display: 'flex', flex: 1, background: 'var(--bg2)', borderRadius: 8, padding: 2, gap: 2, border: '1px solid var(--border)' }}>
              <button onClick={() => setBillPrintMode('thermal')} style={{
                flex: 1, padding: '5px 4px', fontSize: 11, fontWeight: 700, borderRadius: 6, border: 'none',
                background: billPrintMode === 'thermal' ? 'var(--accent)' : 'transparent',
                color: billPrintMode === 'thermal' ? '#fff' : 'var(--text2)',
                cursor: 'pointer', fontFamily: 'var(--font)', transition: 'all 0.15s'
              }}>🧾 Thermal</button>
              <button onClick={() => setBillPrintMode('a4')} style={{
                flex: 1, padding: '5px 4px', fontSize: 11, fontWeight: 700, borderRadius: 6, border: 'none',
                background: billPrintMode === 'a4' ? 'var(--accent)' : 'transparent',
                color: billPrintMode === 'a4' ? '#fff' : 'var(--text2)',
                cursor: 'pointer', fontFamily: 'var(--font)', transition: 'all 0.15s'
              }}>📄 A4 Bill</button>
            </div>
          </div>
          <div style={{ display: 'flex', gap: 8 }}>
            <Btn onClick={() => { if (items.length) setPayModal(true) }} variant="primary" size="md"
              style={{ flex: 1, fontSize: 14 }} disabled={!items.length}>
              Charge
            </Btn>
            <Btn onClick={saveAsQuotation} variant="ghost" size="md"
              style={{ padding: '0 16px', fontSize: 13 }} disabled={!items.length || saving}>
              Save Quote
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
      <Modal open={payModal} onClose={() => setPayModal(false)} title="Process Payment" width={500}>
        <div style={{ textAlign: 'center', marginBottom: 24 }}>
          <div style={{ fontFamily: 'var(--mono)', fontSize: 36, fontWeight: 700, color: 'var(--text)', letterSpacing: -0.5 }}>{fmt(total)}</div>
          <div style={{ fontSize: 13, color: 'var(--text3)', fontWeight: 500, marginTop: 4 }}>{customer.name} · {items.length} item(s)</div>
        </div>

        {splitPayments.length === 0 ? (
          <>
            {/* Standard Mode */}
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(5, 1fr)', gap: 8, marginBottom: 24 }}>
              {[
                { id:'cash', icon:'💵', label:'Cash', color:'var(--green)' },
                { id:'upi', icon:'📱', label:'UPI', color:'var(--blue)' },
                { id:'bank', icon:'🏦', label:'Transfer', color:'var(--blue)' },
                { id:'cheque', icon:'🎫', label:'Cheque', color:'var(--accent)' },
                { id:'credit', icon:'📋', label:'Credit', color:'var(--accent)' }
              ].map(m => {
                const balance = customer.balance || 0
                const hasStoreCredit = balance < 0
                const displayLabel = m.id === 'credit' ? (hasStoreCredit ? 'Store Cr.' : 'Credit') : m.label
                const isDisabled = m.id === 'credit' && (loyaltyMode !== 'none' || pointsUsed > 0 || manualDiscount > 0)
                
                return (
                  <button key={m.id} onClick={() => { if (!isDisabled) onUpdate({ payMethod: m.id }) }} style={{
                    padding: '12px 4px', borderRadius: 10, cursor: isDisabled ? 'not-allowed' : 'pointer',
                    opacity: isDisabled ? 0.4 : 1,
                    border: `1.5px solid ${payMethod === m.id ? m.color : 'var(--border)'}`,
                    background: payMethod === m.id ? `color-mix(in srgb, ${m.color} 8%, transparent)` : 'var(--bg2)',
                    display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 6, fontFamily: 'var(--font)',
                    transition: 'all 0.2s', position: 'relative'
                  }} disabled={isDisabled}>
                    <span style={{ fontSize: 20 }}>{m.icon}</span>
                    <span style={{ fontSize: 11, fontWeight: 700, color: payMethod === m.id ? m.color : 'var(--text2)' }}>{displayLabel}</span>
                    {m.id === 'credit' && balance !== 0 && (
                      <div style={{ 
                        position: 'absolute', top: -6, right: -6, 
                        background: hasStoreCredit ? 'var(--green)' : 'var(--red)', 
                        color: '#fff', fontSize: 9, fontWeight: 700, 
                        padding: '2px 5px', borderRadius: 6, boxShadow: '0 2px 4px rgba(0,0,0,0.1)' 
                      }}>
                        {hasStoreCredit ? `Cr: ${fmt(Math.abs(balance))}` : `Due: ${fmt(balance)}`}
                      </div>
                    )}
                  </button>
                )
              })}
            </div>
            {['upi', 'bank', 'cheque'].includes(payMethod) && (
              <div style={{ marginBottom: 20 }}>
                <Input label="Reference / UTR / Cheque No." value={refNum} onChange={e => setRefNum(e.target.value)} placeholder="Optional details..." />
              </div>
            )}
            {payMethod === 'cash' && (
              <div style={{ marginBottom: 24 }}>
                <Input label="Cash Tendered" value={cashGivenInput} onChange={e => setCashGivenInput(e.target.value)} type="number" placeholder="₹0.00" />
                {cashGiven > 0 && changeDue >= 0 && (
                  <div style={{ marginTop: 12, padding: '12px 16px', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 8, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                    <span style={{ fontWeight: 600, fontSize: 13, color: 'var(--text2)' }}>Change Due</span>
                    <span style={{ fontWeight: 700, fontSize: 18, fontFamily: 'var(--mono)', color: 'var(--text)' }}>{fmt(changeDue)}</span>
                  </div>
                )}
              </div>
            )}
            <Btn block size="md" onClick={() => onUpdate({ splitPayments: [{ method: payMethod, amount: total, reference_number: refNum }] })} variant="ghost" style={{ border: '1px dashed var(--border)', marginBottom: 24 }}>
              ⊕ Split / Multiple Tenders
            </Btn>
          </>
        ) : (
          /* Split Mode */
          <div style={{ marginBottom: 24 }}>
            <div style={{ background: 'var(--bg)', borderRadius: 10, padding: 16, border: '1px solid var(--border)', marginBottom: 12 }}>
              <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 12, borderBottom: '1px solid var(--border)', paddingBottom: 8 }}>
                <span style={{ fontWeight: 700, fontSize: 12, color: 'var(--text3)', textTransform: 'uppercase' }}>Tender Type</span>
                <span style={{ fontWeight: 700, fontSize: 12, color: 'var(--text3)', textTransform: 'uppercase' }}>Amount</span>
              </div>
              <div style={{ display: 'flex', flexDirection: 'column', gap: 10 }}>
                {splitPayments.map((p, idx) => (
                  <div key={idx} style={{ display: 'flex', gap: 8, alignItems: 'center' }}>
                    <select value={p.method} onChange={e => {
                      const next = [...splitPayments]; next[idx].method = e.target.value; onUpdate({ splitPayments: next })
                    }} style={{ flex: 1, padding: '8px 10px', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 6, color: 'var(--text)', fontSize: 13, fontWeight: 600 }}>
                      <option value="cash">💵 Cash</option>
                      <option value="upi">📱 UPI</option>
                      <option value="bank">🏦 Bank Transfer</option>
                      <option value="cheque">🎫 Cheque</option>
                      <option value="credit" disabled={loyaltyMode === 'earn' || loyaltyMode === 'points' || loyaltyMode === 'instant'}>📋 Store Credit / Due</option>
                    </select>
                    <input type="number" value={p.amount} onChange={e => {
                      const next = [...splitPayments]; next[idx].amount = parseFloat(e.target.value) || 0; onUpdate({ splitPayments: next })
                    }} style={{ width: 100, padding: '8px', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 6, textAlign: 'right', fontWeight: 600, color: 'var(--text)', fontFamily: 'var(--mono)' }} />
                    <button onClick={() => {
                      const next = splitPayments.filter((_, i) => i !== idx)
                      onUpdate({ splitPayments: next.length === 0 ? [] : next })
                    }} style={{ color: 'var(--text3)', background: 'none', border: 'none', fontSize: 18, cursor: 'pointer' }}
                    onMouseEnter={e => e.target.style.color = 'var(--red)'} onMouseLeave={e => e.target.style.color = 'var(--text3)'}>✕</button>
                  </div>
                ))}
              </div>
              <Btn block size="sm" variant="ghost" style={{ marginTop: 12 }} 
                   onClick={() => {
                     const sum = splitPayments.reduce((s, p) => s + p.amount, 0)
                     const rem = Math.max(0, total - sum)
                     onUpdate({ splitPayments: [...splitPayments, { method: 'cash', amount: rem }] })
                   }}>
                + Add Tender
              </Btn>
            </div>
            <div style={{ display: 'flex', justifyContent: 'space-between', padding: '0 4px', marginBottom: 16 }}>
              <span style={{ color: 'var(--text2)', fontWeight: 600, fontSize: 13 }}>Total Tenders: {fmt(splitPayments.reduce((s,p)=>s+p.amount, 0))}</span>
              <span style={{ fontWeight: 700, fontSize: 13, color: Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) < 0.01 ? 'var(--green)' : 'var(--red)' }}>
                {Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) < 0.01 ? '✓ Balanced' : `Remaining: ${fmt(total - splitPayments.reduce((s,p)=>s+p.amount, 0))}`}
              </span>
            </div>
            <Btn block variant="ghost" size="sm" onClick={() => onUpdate({ splitPayments: [] })}>Return to Single Tender</Btn>
          </div>
        )}

        {/* Loyalty Warning */}
        {(loyaltyMode !== 'none' || pointsUsed > 0 || manualDiscount > 0 || splitPayments.length > 0 || payMethod === 'credit') && (
          <div style={{ fontSize: 12, color: 'var(--amber)', textAlign: 'center', marginBottom: 20, fontWeight: 600, padding: '10px', background: 'var(--amber-bg)', borderRadius: 8, border: '1px solid color-mix(in srgb, var(--amber) 30%, transparent)' }}>
            Loyalty reward points are disabled for mixed/credit payments and discounted bills.
          </div>
        )}

        <Btn block size="lg" disabled={saving || (splitPayments.length > 0 && Math.abs(total - splitPayments.reduce((s,p)=>s+p.amount, 0)) > 0.01) || (splitPayments.length === 0 && payMethod === 'cash' && cashGiven < total)} 
             onClick={confirmBill}>
          {saving ? 'Processing...' : (bill.isEditParams ? `Update Bill · ${fmt(total)}` : `Complete Payment · ${fmt(total)}`)}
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
              .select('id, name, brand, base_unit, base_price, barcode, hsn_code, tax_rate, discount_ineligible, unit_conversions(sale_unit, base_unit_qty), product_price_tiers(id, min_base_qty, price_per_base_unit, label)')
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
              .select('id, name, brand, base_unit, base_price, barcode, hsn_code, tax_rate, discount_ineligible, unit_conversions(sale_unit, base_unit_qty), product_price_tiers(id, min_base_qty, price_per_base_unit, label)')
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

      {/* ── TOP: App-like tab strip + scan input ── */}
      <div style={{ background: 'var(--bg3)', borderBottom: '1px solid var(--border)', flexShrink: 0 }}>
        
        {/* Tab strip */}
        <div style={{ display: 'flex', alignItems: 'center', padding: '10px 16px 0', gap: 4, overflowX: 'auto', background: 'var(--bg2)' }}>
          {tabs.map(tab => {
            const isActive = tab.id === activeTabId
            const hasItems = (tab.items?.length || 0) > 0 && !tab.done
            return (
              <div key={tab.id} onClick={() => switchTab(tab.id)} style={{
                display: 'flex', alignItems: 'center', gap: 6, padding: '8px 16px',
                borderRadius: '8px 8px 0 0', cursor: 'pointer', userSelect: 'none',
                background: isActive ? 'var(--bg)' : 'transparent',
                border: '1px solid',
                borderColor: isActive ? 'var(--border) var(--border) transparent var(--border)' : 'transparent',
                fontSize: 13, fontWeight: isActive ? 600 : 500,
                color: isActive ? 'var(--accent)' : 'var(--text3)',
                whiteSpace: 'nowrap', transition: 'background 0.15s, color 0.15s', fontFamily: 'var(--font)',
                position: 'relative', top: isActive ? 1 : 0
              }}
              onMouseEnter={e => { if(!isActive) e.currentTarget.style.color = 'var(--text)' }}
              onMouseLeave={e => { if(!isActive) e.currentTarget.style.color = 'var(--text3)' }}
              >
                {hasItems && <span style={{ width: 6, height: 6, borderRadius: '50%', background: 'var(--text3)', flexShrink: 0 }} />}
                {tab.done && <span style={{ fontSize: 10 }}>✅</span>}
                <span>{tabLabel(tab)}</span>
                {tabs.length > 1 && (
                  <button onClick={e => { e.stopPropagation(); handleCloseTab(tab.id) }}
                    style={{ background: 'none', border: 'none', cursor: 'pointer', color: isActive ? 'var(--text3)' : 'inherit', fontSize: 14, padding: '0 4px', borderRadius: 4, marginLeft: 4, opacity: 0.6 }}
                    onMouseEnter={e => e.currentTarget.style.opacity = 1}
                    onMouseLeave={e => e.currentTarget.style.opacity = 0.6}
                  >×</button>
                )}
              </div>
            )
          })}
          <button onClick={addTab} title="New bill tab"
            style={{ width: 28, height: 28, borderRadius: 6, border: '1px dashed var(--border)', background: 'transparent', cursor: 'pointer', color: 'var(--text3)', fontSize: 16, display: 'flex', alignItems: 'center', justifyContent: 'center', marginLeft: 4, flexShrink: 0, transition: 'all 0.15s' }}
            onMouseEnter={e => { e.currentTarget.style.borderColor = 'var(--text)'; e.currentTarget.style.color = 'var(--text)' }}
            onMouseLeave={e => { e.currentTarget.style.borderColor = 'var(--border)'; e.currentTarget.style.color = 'var(--text3)' }}
          >+</button>
          <span style={{ marginLeft: 'auto', fontSize: 11, color: 'var(--text3)', fontWeight: 500, flexShrink: 0, padding: '0 4px' }}>
            {tabs.length} open tab{tabs.length > 1 ? 's' : ''}
          </span>
        </div>
      </div>

      {/* ── Bill content ── */}
      <div style={{ flex: 1, display: 'flex', overflow: 'hidden' }}>
        {tabs.map(tab => (
          <div key={tab.id} style={{ display: tab.id === activeTabId ? 'flex' : 'none', flex: 1, overflow: 'hidden' }}>
            <SingleBill
              bill={tab}
              customers={customers}
              promo={promo}
              scanKeyVal={scanKeyVal}
              onUpdate={patch => updateTab(tab.id, patch)}
              onComplete={result => onComplete(tab.id, result)}
            />
          </div>
        ))}
      </div>
    </div>
  )
}
