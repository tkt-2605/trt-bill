import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { printThermalRaw, printInkjet } from '../lib/print'
import { buildBillOfSupplyHtml } from '../lib/billTemplates'
import { buildRawReceipt } from '../lib/receipt_utils'
import { Card, Table, Btn, fmt, PageHeader, Modal, Spinner, Badge, Input } from '../components/UI'
import { useAuth } from '../store/authStore'
import toast from 'react-hot-toast'
import { useNavigate } from 'react-router-dom'

export default function Bills() {
  const { user, registerName } = useAuth()
  const [bills, setBills]               = useState([])
  const [loading, setLoading]           = useState(true)
  const [selected, setSelected]         = useState(null)
  const [items, setItems]               = useState([])
  const [itemsLoading, setItemsLoading] = useState(false)
  const [search, setSearch]             = useState('')
  const [filter, setFilter]             = useState('all')
  const [showCancelled, setShowCancelled] = useState(false)
  const [deleting, setDeleting]         = useState(false)
  const [confirmDelete, setConfirmDelete] = useState(null)
  const [returnModal, setReturnModal]   = useState(null)
  const [returnItems, setReturnItems]   = useState([])
  const [returnSaving, setReturnSaving] = useState(false)

  // Date range filter
  const today = new Date().toISOString().split('T')[0]
  const [dateFrom, setDateFrom] = useState('')
  const [dateTo, setDateTo]     = useState('')
  
  const navigate = useNavigate()

  useEffect(() => { loadBills() }, [showCancelled, dateFrom, dateTo])

  async function loadBills() {
    setLoading(true)
    let q = supabase
      .from('bills')
      .select('*, customers(name), payments(method,amount), bill_returns(total_refund), profiles!bills_created_by_fkey(username, full_name)')
      .order('created_at', { ascending: false })
      .limit(300)
    if (showCancelled) q = q.eq('status', 'cancelled')
    else q = q.neq('status', 'cancelled')
    if (dateFrom) q = q.gte('bill_date', dateFrom)
    if (dateTo)   q = q.lte('bill_date', dateTo)
    const { data } = await q
    setBills(data || [])
    setLoading(false)
  }

  async function reprintReceipt(bill, billItems) {
    try {
      const { data } = await supabase.from('promo_settings').select('*').single()
      const opts = {
        billNumber: bill.bill_number,
        customerName: bill.customers?.name || 'Walk-in Customer',
        items: billItems.map(i => ({
          products: { name: i.products?.name },
          qty: i.qty,
          sale_unit: i.sale_unit,
          unit_price: i.unit_price,
          line_total: i.line_total,
          cgst_rate: i.cgst_rate || 0,
          cgst_amount: i.cgst_amount || 0,
          sgst_rate: i.sgst_rate || 0,
          sgst_amount: i.sgst_amount || 0,
          taxable_value: i.taxable_value || 0,
          hsn: i.hsn || ''
        })),
        total: bill.total_amount,
        discount: bill.discount || 0,
        subtotal: bill.total_amount + (bill.discount || 0),
        payMethod: bill.payments?.[0]?.method || 'cash',
        payments: bill.payments || [],
        printedAt: new Date().toISOString()
      }
      const raw = buildRawReceipt(opts)
      await printThermalRaw(raw)
      toast.success("Receipt sent to printer")
    } catch (e) {
      toast.error("Reprint failed: " + e.message)
    }
  }

  async function printA4BillOfSupply(bill, billItems) {
    try {
      const html = buildBillOfSupplyHtml({
        billNumber: bill.bill_number,
        customerName: bill.customers?.name || 'Walk-in Customer',
        customerPhone: bill.customers?.phone,
        items: billItems.map(i => ({
          product_name: i.products?.name,
          brand: i.products?.brand,
          qty: i.qty,
          sale_unit: i.sale_unit,
          unit_price: i.unit_price,
          line_total: i.line_total,
          cgst_rate: i.cgst_rate || 0,
          cgst_amount: i.cgst_amount || 0,
          sgst_rate: i.sgst_rate || 0,
          sgst_amount: i.sgst_amount || 0,
          taxable_value: i.taxable_value || 0,
          hsn: i.hsn || ''
        })),
        total: bill.total_amount,
        discount: bill.discount || 0,
        subtotal: bill.total_amount + (bill.discount || 0),
        payments: bill.payments || [],
        payMethod: bill.payments?.[0]?.method || 'cash',
        printedAt: bill.bill_date || new Date().toISOString()
      })
      await printInkjet(html)
      toast.success("A4 Bill of Supply sent to printer")
    } catch (e) {
      toast.error("Print failed: " + e.message)
    }
  }

  async function openBill(bill) {
    setSelected(bill)
    setItems([])
    setItemsLoading(true)
    
    try {
      // Fetch items first
      const { data: fetchItems, error: itemsErr } = await supabase
        .from('bill_items')
        .select('*, products(name,brand,return_ineligible)')
        .eq('bill_id', bill.id)
      
      if (itemsErr) throw itemsErr

      // Fetch prior returns for these items to show in the preview
      const itemIds = fetchItems?.map(i => i.id) || []
      let returnedMap = {}
      
      if (itemIds.length > 0) {
        const { data: returnsData } = await supabase
          .from('bill_return_items')
          .select('bill_item_id, qty_returned')
          .in('bill_item_id', itemIds)

        for (const r of returnsData || []) {
          returnedMap[r.bill_item_id] = (returnedMap[r.bill_item_id] || 0) + Number(r.qty_returned)
        }
      }

      setItems(fetchItems.map(i => ({ ...i, qty_returned: returnedMap[i.id] || 0 })))
    } catch (e) {
      toast.error(e.message)
    } finally {
      setItemsLoading(false)
    }
  }

  async function logCashCounterMovement({ amount, direction, sourceType, sourceId = null, reference = null, meta = {} }) {
    try {
      await supabase.rpc('record_cash_movement', {
        p_amount: amount,
        p_direction: direction,
        p_source_type: sourceType,
        p_source_id: sourceId,
        p_user_id: user?.id || null,
        p_payment_method: 'cash',
        p_reference: reference,
        p_register_name: registerName || 'Main Register',
        p_meta: meta,
      })
    } catch (_) {
      // Non-blocking fallback so cancel/restore does not fail if cash RPC is unavailable.
      try {
        await supabase.from('activity_log').insert({
          user_id: user?.id || null,
          action: direction === 'in' ? 'CASH_IN' : 'CASH_OUT',
          entity_type: 'cash_counter',
          entity_id: sourceId,
          details: {
            amount,
            direction,
            source_type: sourceType,
            reference,
            ...meta,
          },
        })
      } catch (_) {}
    }
  }

  async function getBillPaymentMethod(billId, fallback = null) {
    try {
      const { data, error } = await supabase
        .from('payments')
        .select('method')
        .eq('bill_id', billId)
        .order('id', { ascending: true })
        .limit(1)
      if (error) throw error
      return data?.[0]?.method || fallback
    } catch (_) {
      return fallback
    }
  }

  async function getBillCashNetAmount(billId) {
    const { data, error } = await supabase
      .from('cash_movements')
      .select('direction,amount,source_type')
      .eq('source_id', billId)
      .in('source_type', ['bill_sale', 'bill_cancel_refund', 'bill_restore_reinstate'])

    if (error) return 0
    return (data || []).reduce((sum, row) => {
      const amt = parseFloat(row.amount || 0)
      return sum + (row.direction === 'in' ? amt : -amt)
    }, 0)
  }


  // ── Soft delete (cancel) — delegates to atomic cancel_bill RPC ──
  async function softDelete(bill) {
    setDeleting(true)
    try {
      const { error } = await supabase.rpc('cancel_bill', {
        p_bill_id:     bill.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Log cash counter reversal for cancelled cash bills
      try {
        const reversalAmount = billCashNet > 0
          ? billCashNet
          : (bill.payments?.filter(p => p.method === 'cash').reduce((s, p) => s + (parseFloat(p.amount) || 0), 0) || 0)
        if (reversalAmount > 0) {
          await logCashCounterMovement({
            amount: parseFloat(reversalAmount.toFixed(2)),
            direction: 'out',
            sourceType: 'bill_cancel_refund',
            sourceId: bill.id,
            reference: bill.bill_number,
            meta: {
              bill_number: bill.bill_number,
              customer_id: bill.customer_id,
              customer_name: bill.customers?.name || 'Walk-in',
              reason: 'Bill cancelled',
            },
          })
        }
      } catch (_) { /* cash movement is non-blocking */ }

      toast.success(`Bill ${bill.bill_number} cancelled`)
      setConfirmDelete(null); setSelected(null); loadBills()
    } catch (e) {
      toast.error(e.message || 'Failed to cancel')
    } finally {
      setDeleting(false)
    }
  }

  async function restoreBill(bill) {
    setDeleting(true)
    try {
      const { error } = await supabase.rpc('restore_bill', {
        p_bill_id:     bill.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Re-apply cash counter movement for restored cash bills
      try {
        const totalCash = bill.payments?.filter(p => p.method === 'cash').reduce((s, p) => s + (parseFloat(p.amount) || 0), 0) || 0
        const reinstateAmount = billCashNet < 0
          ? Math.abs(billCashNet)
          : totalCash
        if (reinstateAmount > 0) {
          await logCashCounterMovement({
            amount: parseFloat(reinstateAmount.toFixed(2)),
            direction: 'in',
            sourceType: 'bill_restore_reinstate',
            sourceId: bill.id,
            reference: bill.bill_number,
            meta: {
              bill_number: bill.bill_number,
              customer_id: bill.customer_id,
              customer_name: bill.customers?.name || 'Walk-in',
              reason: 'Bill restored',
            },
          })
        }
      } catch (_) { /* cash movement is non-blocking */ }

      toast.success(`Bill ${bill.bill_number} restored`)
      setSelected(null); loadBills()
    } catch (e) {
      toast.error(e.message || 'Failed to restore bill')
    } finally {
      setDeleting(false)
    }
  }
  function copyToBilling(bill) {
    navigate('/billing', { state: { copyBill: { ...bill, items } } })
  }


  async function openReturn(bill, billItems) {
    setReturnModal(bill)
    const baseItems = billItems || []

    // N-04 FIX: fetch prior returns to compute remaining returnable qty per item
    const { data: priorReturns } = await supabase
      .from('bill_return_items')
      .select('bill_item_id, qty_returned')
      .in('bill_item_id', baseItems.map(i => i.id))

    const returnedByItem = {}
    for (const r of priorReturns || []) {
      returnedByItem[r.bill_item_id] = (returnedByItem[r.bill_item_id] || 0) + Number(r.qty_returned)
    }

    setReturnItems(baseItems.map(i => ({
      ...i,
      return_qty: '0',
      max_returnable: i.products?.return_ineligible ? 0 : (i.qty - (returnedByItem[i.id] || 0)),
    })))
  }

  async function processReturn() {
    const toReturn = returnItems.filter(i => parseFloat(i.return_qty) > 0)
    if (!toReturn.length) { toast.error('Enter a return quantity for at least one item'); return }

    // N-04 FIX: cap against max_returnable (remaining after prior returns)
    for (const item of toReturn) {
      if (parseFloat(item.return_qty) > item.max_returnable) {
        toast.error(`Only ${item.max_returnable} unit(s) of "${item.products?.name}" can still be returned`)
        return
      }
    }

    setReturnSaving(true)
    try {
      const totalRefund = toReturn.reduce((s, i) =>
        s + parseFloat(i.return_qty) * (i.unit_price || 0), 0)

      // Single atomic RPC — handles bill_returns, bill_return_items,
      // stock restoration, and credit reversal in one transaction.
      const { data: result, error } = await supabase.rpc('return_bill', {
        p_data: {
          bill_id:      returnModal.id,
          operator_id:  user?.id || null,
          notes:        'Manual return',
          items: toReturn.map(i => ({
            bill_item_id:        i.id,
            product_id:          i.product_id,
            qty_returned:        parseFloat(i.return_qty),
            base_units_returned: parseFloat(i.return_qty) * (i.base_units / i.qty),
            refund_amount:       parseFloat(i.return_qty) * i.unit_price,
          })),
        },
      })
      if (error) throw error

      // Cash counter log — only for Walk-in (id=1). 
      // Registered customers now unconditionally receive Store Credit, so no cash leaves the drawer.
      try {
        if (returnModal.customer_id === 1) {
          const totalCashPaid = returnModal.payments
            ?.filter(p => p.method === 'cash')
            .reduce((s, p) => s + (parseFloat(p.amount) || 0), 0) || 0
          if (totalCashPaid > 0 && returnModal.total_amount > 0) {
            const cashRefund = parseFloat(
              (totalRefund * (totalCashPaid / returnModal.total_amount)).toFixed(2)
            )
            if (cashRefund > 0) {
              await logCashCounterMovement({
                amount:     cashRefund,
                direction:  'out',
                sourceType: 'bill_return_refund',
                sourceId:   returnModal.id,
                reference:  returnModal.bill_number,
                meta: {
                  bill_number:  returnModal.bill_number,
                  total_refund: parseFloat(totalRefund.toFixed(2)),
                  cash_refund:  cashRefund,
                  reason:       'Return refund',
                },
              })
            }
          }
        }
      } catch (_) { /* non-blocking */ }

      toast.success(`Return processed — ₹${totalRefund.toFixed(2)} refund`)
      setReturnModal(null); setReturnItems([]); setSelected(null); loadBills()
    } catch (e) {
      toast.error(e.message || 'Return failed')
    } finally {
      setReturnSaving(false)
    }
  }

  // ── Filter logic ──────────────────────────────────────────────
  const filtered = bills.filter(b => {
    const s = search.toLowerCase()
    const matchSearch = !s || b.bill_number?.toLowerCase().includes(s) || b.customers?.name?.toLowerCase().includes(s)
    const matchFilter = filter === 'all' || b.payments?.some(p => p.method === filter)
    return matchSearch && matchFilter
  })

  const activeFiltered   = filtered.filter(b => b.status !== 'cancelled')
  // Unify Revenue Definition: All Non-Cancelled Bills Minus Refunds
  const totalRevenue = activeFiltered.reduce((s, b) => {
    const refund = b.bill_returns?.reduce((rs, r) => rs + parseFloat(r.total_refund||0), 0) || 0;
    return s + parseFloat(b.total_amount || 0) - refund;
  }, 0)

  const statusStyle = s => ({
    paid:      { bg: 'var(--green-bg)',  color: 'var(--green)'  },
    // N-01 FIX: amber badge for unpaid credit bills
    unpaid:    { bg: 'var(--amber-bg)', color: 'var(--amber)'  },
    cancelled: { bg: 'var(--red-bg)',   color: 'var(--red)'    },
    draft:     { bg: 'var(--bg3)',      color: 'var(--text2)' },
  }[s] || { bg: 'var(--bg3)', color: 'var(--text2)' })

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Bills" sub={`${activeFiltered.length} invoices · ${fmt(totalRevenue)}`} />

      {/* Filters row */}
      <div style={{ display: 'flex', gap: 10, marginBottom: 20, flexWrap: 'wrap', alignItems: 'center' }}>
        {/* Search */}
        <div style={{ position: 'relative', flex: 1, minWidth: 200 }}>
          <span style={{ position: 'absolute', left: 12, top: '50%', transform: 'translateY(-50%)' }}>🔍</span>
          <input value={search} onChange={e => setSearch(e.target.value)} placeholder="Search invoice or customer…"
            style={{ width: '100%', padding: '10px 12px 10px 36px', background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)' }}
            onFocus={e => e.target.style.borderColor = 'var(--accent)'}
            onBlur={e => e.target.style.borderColor = 'var(--border)'}
          />
        </div>

        {/* Date range */}
        <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
          <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--text3)', whiteSpace: 'nowrap' }}>From</span>
          <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)}
            style={{ padding: '9px 10px', background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)', cursor: 'pointer' }}
            onFocus={e => e.target.style.borderColor = 'var(--accent)'}
            onBlur={e => e.target.style.borderColor = 'var(--border)'}
          />
          <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--text3)' }}>To</span>
          <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)}
            style={{ padding: '9px 10px', background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)', cursor: 'pointer' }}
            onFocus={e => e.target.style.borderColor = 'var(--accent)'}
            onBlur={e => e.target.style.borderColor = 'var(--border)'}
          />
          {(dateFrom || dateTo) && (
            <button onClick={() => { setDateFrom(''); setDateTo('') }}
              style={{ background: 'var(--bg3)', border: 'none', borderRadius: 8, padding: '8px 10px', cursor: 'pointer', fontSize: 12, fontWeight: 700, color: 'var(--text3)' }}>✕ Clear</button>
          )}
        </div>

        {/* Payment method filter */}
        <div style={{ display: 'flex', gap: 4, background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, padding: 4 }}>
          {['all','cash','upi','credit'].map(f => (
            <button key={f} onClick={() => setFilter(f)} style={{
              padding: '7px 12px', borderRadius: 7, border: 'none',
              background: filter === f ? 'var(--ink)' : 'transparent',
              color: filter === f ? '#fff' : 'var(--text2)',
              cursor: 'pointer', fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700, textTransform: 'capitalize',
            }}>{f}</button>
          ))}
        </div>

        {/* Show cancelled toggle */}
        <button onClick={() => setShowCancelled(v => !v)} style={{
          padding: '9px 14px', borderRadius: 10,
          border: `2px solid ${showCancelled ? 'var(--red)' : 'var(--border)'}`,
          background: showCancelled ? 'var(--red-bg)' : 'var(--bg2)', cursor: 'pointer',
          fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700,
          color: showCancelled ? 'var(--red)' : 'var(--text2)',
        }}>
          {showCancelled ? '🗑 Showing cancelled only' : '🗑 Show cancelled only'}
        </button>
      </div>

      {/* Summary cards */}
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 12, marginBottom: 20 }}>
        {['cash','upi','credit'].map(method => {
          const total = bills
            .filter(b => b.status !== 'cancelled')
            .reduce((s, b) => s + (b.payments?.filter(p => p.method === method).reduce((ps, p) => ps + (parseFloat(p.amount) || 0), 0) || 0), 0)
          const colors = { cash:'var(--green)', upi:'var(--blue)', credit:'var(--amber)' }
          return (
            <Card key={method} style={{ padding: '14px 18px' }}>
              <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>{method}</div>
              <div style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: colors[method] }}>{fmt(total)}</div>
            </Card>
          )
        })}
        <Card style={{ padding: '14px 18px' }}>
          <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>Total</div>
          <div style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--accent)' }}>{fmt(totalRevenue)}</div>
        </Card>
      </div>

      <Card>
        <Table loading={loading}
          columns={[
            { key: 'bill_number', label: 'Invoice',  mono: true, nowrap: true },
            { key: 'bill_date',   label: 'Date',     dim: true,  nowrap: true },
            { key: 'customer',    label: 'Customer', render: r => r.customers?.name || 'Walk-in' },
            { key: 'operator',    label: 'Operator', render: r => r.profiles?.full_name || r.profiles?.username || '—', dim: true },
            { key: 'total',       label: 'Total',    right: true, mono: true, bold: true, render: r => fmt(r.total_amount) },
            { key: 'payment',     label: 'Payment',  render: r => {
              const methods = [...new Set(r.payments?.map(p => p.method) || [])]
              const colors = { cash:'var(--green)', upi:'var(--blue)', credit:'var(--amber)', bank: 'var(--blue)', cheque: 'var(--amber)' }
              return (
                <div style={{ display: 'flex', gap: 4, flexWrap: 'wrap' }}>
                  {methods.map(m => (
                    <span key={m} style={{ background: colors[m]?colors[m]+'18':'var(--bg3)', color: colors[m]||'var(--text2)', borderRadius:20, padding:'2px 8px', fontSize:10, fontWeight:700, border:`1px solid ${colors[m]?colors[m]+'44':'var(--border)'}`, textTransform: 'uppercase' }}>{m}</span>
                  ))}
                </div>
              )
            }},
            { key: 'status', label: 'Status', render: r => {
              const s = statusStyle(r.status)
              return <span style={{ background:s.bg, color:s.color, borderRadius:20, padding:'3px 10px', fontSize:12, fontWeight:700 }}>{r.status}</span>
            }},
            { key: 'actions', label: '', render: r => (
              r.status !== 'cancelled'
                ? <button onClick={e => { e.stopPropagation(); setConfirmDelete(r) }}
                    style={{ background:'var(--red-bg)', border:'1.5px solid var(--red)', color:'var(--red)', borderRadius:8, padding:'5px 10px', cursor:'pointer', fontSize:12, fontWeight:700, fontFamily:'var(--font)' }}>
                    🗑 Cancel
                  </button>
                : <button onClick={e => { e.stopPropagation(); restoreBill(r) }}
                    style={{ background:'var(--green-bg)', border:'1.5px solid var(--green)', color:'var(--green)', borderRadius:8, padding:'5px 10px', cursor:'pointer', fontSize:12, fontWeight:700, fontFamily:'var(--font)' }}>
                    ↩ Restore
                  </button>
            )},
          ]}
          rows={filtered}
          onRowClick={openBill}
          emptyMsg="No bills found"
        />
      </Card>

      {/* Bill detail modal */}
      <Modal open={!!selected} onClose={() => setSelected(null)} title={selected?.bill_number} width={580}>
        {selected && (
          <div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10, marginBottom: 20 }}>
              {[
                { l: 'Date',     v: selected.bill_date },
                { l: 'Customer', v: selected.customers?.name || 'Walk-in Customer' },
                { l: 'Operator', v: selected.profiles?.full_name || selected.profiles?.username || '—' },
                { l: 'Status',   v: selected.status },
              ].map(r => (
                <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                </div>
              ))}
            </div>

            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Payments</div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: 12, marginBottom: 20 }}>
              {(selected.payments || []).map((p, i) => (
                <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: i < selected.payments.length - 1 ? '1px solid var(--border)' : 'none' }}>
                  <span style={{ fontWeight: 700, fontSize: 13, textTransform: 'uppercase' }}>{p.method}</span>
                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(p.amount)}</span>
                </div>
              ))}
            </div>
            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Items</div>
            {itemsLoading
              ? <div style={{ padding: 20, display: 'flex', justifyContent: 'center' }}><Spinner size={24} /></div>
              : items.map((item, i) => (
              <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '10px 0', borderBottom: '1px solid var(--border)', fontSize: 14 }}>
                <div>
                  <div style={{ fontWeight: 700 }}>{item.products?.name}</div>
                  <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>
                    {item.qty} × {item.sale_unit} @ {fmt(item.unit_price)}
                    {item.qty_returned > 0 && (
                      <span style={{ marginLeft: 8, color: 'var(--red)', background: 'var(--red-bg)', padding: '2px 6px', borderRadius: 6, fontSize: 10, fontWeight: 800, border: '1px solid var(--red)' }}>
                        ↩ RETURNED: {item.qty_returned}
                      </span>
                    )}
                  </div>
                </div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(item.line_total)}</div>
              </div>
            ))}
            <div style={{ marginTop: 16, background: 'var(--bg3)', borderRadius: 12, padding: '14px 16px', marginBottom: 20 }}>
              {selected.discount > 0 && (
                <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--text2)', marginBottom: 8 }}>
                  <span>Discount</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(selected.discount)}</span>
                </div>
              )}
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 20, fontWeight: 900 }}>
                <span>Total</span>
                <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(selected.total_amount)}</span>
              </div>
            </div>
            <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
              <button onClick={() => reprintReceipt(selected, items)}
                style={{ background: 'var(--blue)', color: '#fff', border: 'none', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 13, fontWeight: 800, fontFamily: 'var(--font)' }}>
                🖨 Reprint Receipt
              </button>
              <button onClick={() => printA4BillOfSupply(selected, items)}
                style={{ background: 'var(--accent)', color: '#fff', border: 'none', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 13, fontWeight: 800, fontFamily: 'var(--font)' }}>
                📄 Bill of Supply (A4)
              </button>
              <button onClick={() => copyToBilling(selected)}
                style={{ background: 'var(--ink)', border: '2px solid var(--ink)', color: '#fff', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 13, fontWeight: 800, fontFamily: 'var(--font)' }}>
                📋 Copy to Billing
              </button>
              {selected.status !== 'cancelled' && (
                <>
                  <button onClick={() => openReturn(selected, items)}
                    style={{ background: 'var(--blue-bg)', border: '2px solid var(--blue)', color: 'var(--blue)', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                    ↩ Process Return
                  </button>
                  <button onClick={() => setConfirmDelete(selected)}
                    style={{ background: 'var(--red-bg)', border: '2px solid var(--red)', color: 'var(--red)', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                    🗑 Cancel Bill
                  </button>
                </>
              )}
            </div>
            {selected.status === 'cancelled' && (
              <button onClick={() => restoreBill(selected)}
                style={{ background: 'var(--green-bg)', border: '2px solid var(--green)', color: 'var(--green)', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                ↩ Restore Bill
              </button>
            )}
          </div>
        )}
      </Modal>

      {/* Confirm cancel modal */}
      <Modal open={!!confirmDelete} onClose={() => setConfirmDelete(null)} title="Cancel Bill?" width={420}>
        {confirmDelete && (
          <div>
            <div style={{ background: 'var(--red-bg)', border: '2px solid var(--red)', borderRadius: 12, padding: '16px 18px', marginBottom: 20 }}>
              <div style={{ fontWeight: 800, fontSize: 15, color: 'var(--red)', marginBottom: 6 }}>⚠ This will cancel the bill</div>
              <div style={{ fontSize: 13, fontWeight: 600, color: 'var(--text2)', lineHeight: 1.6 }}>
                Bill <strong>{confirmDelete.bill_number}</strong> — {fmt(confirmDelete.total_amount)}<br/>
                Stock will be restored. Credit balance reversed if applicable.<br/>
                The bill is not deleted — you can restore it later.
              </div>
            </div>
            <div style={{ display: 'flex', gap: 10, justifyContent: 'flex-end' }}>
              <Btn onClick={() => setConfirmDelete(null)} variant="ghost">Go Back</Btn>
              <Btn onClick={() => softDelete(confirmDelete)} variant="danger" loading={deleting}>
                {deleting ? '' : 'Yes, Cancel Bill'}
              </Btn>
            </div>
          </div>
        )}
      </Modal>

      {/* Return modal */}
      <Modal open={!!returnModal} onClose={() => { setReturnModal(null); setReturnItems([]) }} title={`Return — ${returnModal?.bill_number}`} width={560}>
        {returnModal && (
          <div>
            <div style={{ fontSize: 13, color: 'var(--blue)', fontWeight: 700, marginBottom: 16, padding: '12px 14px', background: 'var(--blue-bg)', borderRadius: 10, border: '1.5px solid var(--blue)', lineHeight: 1.5 }}>
              🛡 <strong>Permanent Store Credit:</strong> Refund totals will be added to the customer's account as <strong>non-expiring Store Credit</strong>. 
              <br/>This balance can be used for future exchanges or purchases via the <strong>"Credit"</strong> payment method.
            </div>
            {returnItems.map((item, i) => (
              <div key={i} style={{ display: 'flex', alignItems: 'center', gap: 12, padding: '12px 0', borderBottom: '1px solid var(--border)' }}>
                <div style={{ flex: 1 }}>
                  <div style={{ fontWeight: 700, fontSize: 14 }}>{item.products?.name}</div>
                  <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>Sold: {item.qty} × {item.sale_unit} · {fmt(item.unit_price)}/{item.sale_unit} · <span style={{ color: item.max_returnable === 0 ? 'var(--red)' : 'var(--amber)' }}>{item.products?.return_ineligible ? 'Returnable: 0 (Item Not Returnable)' : `Returnable: ${item.max_returnable ?? item.qty}`}</span></div>
                </div>
                <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                  <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--text3)' }}>Return qty:</span>
                  <input type="number" min={0} max={item.max_returnable ?? item.qty} value={item.return_qty} disabled={item.products?.return_ineligible}
                    onChange={e => setReturnItems(prev => prev.map((x, idx) => idx === i ? { ...x, return_qty: e.target.value } : x))}
                    style={{ width: 70, padding: '7px 10px', background: 'var(--bg3)', border: '2px solid var(--border)', borderRadius: 8, fontSize: 14, fontFamily: 'var(--mono)', fontWeight: 700, outline: 'none', color: 'var(--ink)', textAlign: 'center' }}
                    onFocus={e => e.target.style.borderColor = 'var(--accent)'}
                    onBlur={e => e.target.style.borderColor = 'var(--border)'}
                  />
                </div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 800, minWidth: 70, textAlign: 'right', color: 'var(--blue)' }}>
                  {fmt(parseFloat(item.return_qty || 0) * item.unit_price)}
                </div>
              </div>
            ))}
            <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 16, paddingTop: 12, borderTop: '2px solid var(--border)', fontWeight: 900, fontSize: 18 }}>
              <span>Store Credit (Permanent)</span>
              <span style={{ fontFamily: 'var(--mono)', color: 'var(--blue)' }}>
                {fmt(returnItems.reduce((s, i) => s + parseFloat(i.return_qty || 0) * i.unit_price, 0))}
              </span>
            </div>
            <div style={{ marginTop: 20 }}>
              <Btn onClick={processReturn} variant="primary" size="lg" style={{ width: '100%' }} loading={returnSaving}>
                {returnSaving ? '' : 'Issue Store Credit & Restore Stock'}
              </Btn>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}
