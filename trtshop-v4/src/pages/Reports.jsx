// Reports — Comprehensive GST + Sales Dashboard (v3.18)
// ─────────────────────────────────────────────────────────────────
// Tabs:
//   📊 Overview      — payment-method split, returns impact, loyalty health
//   🧾 GST           — CGST vs SGST collected/reversed (per HSN, daily)
//   ⚖️ Balance Sheet — gross profit, payables, receivables, product margin
//   🚚 Purchases     — supplier/product spend (date-filtered)
// ─────────────────────────────────────────────────────────────────
import { useState, useEffect, useMemo } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, fmt, PageHeader, Table, Spinner, Modal } from '../components/UI'
import { BarChart, Bar, XAxis, YAxis, Tooltip, ResponsiveContainer, PieChart, Pie, Cell, Legend } from 'recharts'

const PAY_COLORS = {
  cash:   'var(--green)',
  upi:    'var(--blue)',
  bank:   'var(--accent)',
  cheque: 'var(--amber)',
  credit: 'var(--red)',
  card:   'var(--accent)',
}

function StatTile({ label, value, sub, color = 'var(--text)', icon }) {
  return (
    <Card style={{ padding: '18px 22px', borderLeft: `4px solid ${color}` }}>
      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 6 }}>
        <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1 }}>{label}</div>
        {icon && <span style={{ fontSize: 16 }}>{icon}</span>}
      </div>
      <div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color }}>{value}</div>
      {sub && <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>{sub}</div>}
    </Card>
  )
}

function SectionTitle({ title, sub, right }) {
  return (
    <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-end', marginBottom: 14 }}>
      <div>
        <div style={{ fontWeight: 800, fontSize: 16 }}>{title}</div>
        {sub && <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>{sub}</div>}
      </div>
      {right}
    </div>
  )
}

function Reports() {
  const [tab, setTab] = useState('overview')
  const [loading, setLoading] = useState(true)

  // Date window — applies to overview + GST tabs
  const [dateFrom, setDateFrom] = useState(() => {
    const d = new Date(); d.setDate(d.getDate() - 30)
    return d.toISOString().split('T')[0]
  })
  const [dateTo, setDateTo] = useState(() => new Date().toISOString().split('T')[0])

  // Source data (live, filtered)
  const [bills, setBills]         = useState([])
  const [billItems, setBillItems] = useState([])
  const [returns, setReturns]     = useState([])
  const [returnItems, setRetItems] = useState([])
  const [payments, setPayments]   = useState([])
  const [loyalty, setLoyalty]     = useState([])

  // All-time (Balance Sheet) data
  const [allBillItems, setAllBillItems] = useState([])
  const [allPos, setAllPos]       = useState([])
  const [suppliers, setSuppliers] = useState([])
  const [creditCust, setCreditCust] = useState([])

  // Purchase tab (its own date window)
  const [pos, setPOs] = useState([])
  const [poDateFrom, setPoDateFrom] = useState(dateFrom)
  const [poDateTo, setPoDateTo]     = useState(dateTo)

  const [previewBill, setPreviewBill] = useState(null)

  // Load date-filtered streams when window changes
  useEffect(() => {
    let cancelled = false
    setLoading(true)

    async function run() {
      const fromTs = `${dateFrom}T00:00:00+00:00`
      const toTs   = `${dateTo}T23:59:59+00:00`

      // Bills + payments inside window (exclude cancelled — they don't count
      // toward revenue or tax)
      const { data: billsData } = await supabase
        .from('bills')
        .select('id, bill_number, bill_date, customer_id, total_amount, subtotal, discount, points_added, points_used, status, customers(name)')
        .neq('status', 'cancelled')
        .gte('bill_date', dateFrom)
        .lte('bill_date', dateTo)

      const billIds = (billsData || []).map(b => b.id)

      const [biRes, pmtRes, retRes, retItemsRes, loyRes] = await Promise.all([
        billIds.length
          ? supabase.from('bill_items')
              .select('bill_id, product_id, qty, line_total, taxable_value, cgst_rate, cgst_amount, sgst_rate, sgst_amount, products(name, hsn_code)')
              .in('bill_id', billIds)
          : Promise.resolve({ data: [] }),
        billIds.length
          ? supabase.from('payments').select('bill_id, method, amount').in('bill_id', billIds)
          : Promise.resolve({ data: [] }),
        supabase.from('bill_returns')
          .select('id, bill_id, return_date, total_refund, notes, created_at, bills(bill_number)')
          .gte('return_date', dateFrom).lte('return_date', dateTo),
        supabase.from('bill_return_items')
          .select('return_id, product_id, qty_returned, refund_amount, cgst_amount, sgst_amount, products(name, hsn_code), bill_returns!inner(return_date)')
          .gte('bill_returns.return_date', dateFrom)
          .lte('bill_returns.return_date', dateTo),
        supabase.from('loyalty_ledger')
          .select('id, customer_id, bill_id, entry_type, points_change, balance_after, created_at, customers(name)')
          .gte('created_at', fromTs).lte('created_at', toTs),
      ])

      if (cancelled) return
      setBills(billsData || [])
      setBillItems(biRes.data || [])
      setPayments(pmtRes.data || [])
      setReturns(retRes.data || [])
      setRetItems(retItemsRes.data || [])
      setLoyalty(loyRes.data || [])
      setLoading(false)
    }

    run()
    return () => { cancelled = true }
  }, [dateFrom, dateTo])

  // Load all-time + master data once
  useEffect(() => {
    supabase.from('bill_items')
      .select('qty, base_units, line_total, taxable_value, cgst_amount, sgst_amount, products(name, brand, base_price, cost_price)')
      .then(({ data }) => setAllBillItems(data || []))
    supabase.from('purchase_orders')
      .select('total_amount, suppliers(name), purchase_order_items(line_total, qty_ordered, products(name, brand, base_unit))')
      .eq('status', 'received')
      .then(({ data }) => setAllPos(data || []))
    supabase.from('suppliers').select('id,name,balance').eq('is_active', true)
      .then(({ data }) => setSuppliers(data || []))
    supabase.from('customers').select('id,name,balance,credit_limit').neq('id', 1).eq('is_active', true)
      .then(({ data }) => setCreditCust(data || []))
  }, [])

  // Purchase analytics (separate date window)
  useEffect(() => {
    supabase.from('purchase_orders')
      .select('id, po_number, total_amount, order_date, received_date, status, suppliers(name), purchase_order_items(*, products(name, brand, base_unit))')
      .eq('status', 'received')
      .then(({ data }) => {
        const all = data || []
        setPOs(all.filter(p => {
          const d = p.received_date || p.order_date || ''
          return d >= poDateFrom && d <= poDateTo
        }))
      })
  }, [poDateFrom, poDateTo])

  // ─── Aggregations (memoized, recomputed when source data changes) ───

  const gross = useMemo(() => {
    const grossRevenue   = bills.reduce((s, b) => s + parseFloat(b.total_amount || 0), 0)
    const totalRefunds   = returns.reduce((s, r) => s + parseFloat(r.total_refund || 0), 0)
    const netRevenue     = grossRevenue - totalRefunds
    const billCount      = bills.length
    const avgBill        = billCount ? grossRevenue / billCount : 0
    const totalDiscount  = bills.reduce((s, b) => s + parseFloat(b.discount || 0), 0)
    return { grossRevenue, totalRefunds, netRevenue, billCount, avgBill, totalDiscount }
  }, [bills, returns])

  const tax = useMemo(() => {
    const cgstCollected  = billItems.reduce((s, i) => s + parseFloat(i.cgst_amount || 0), 0)
    const sgstCollected  = billItems.reduce((s, i) => s + parseFloat(i.sgst_amount || 0), 0)
    const cgstReversed   = returnItems.reduce((s, i) => s + parseFloat(i.cgst_amount || 0), 0)
    const sgstReversed   = returnItems.reduce((s, i) => s + parseFloat(i.sgst_amount || 0), 0)
    const taxableValue   = billItems.reduce((s, i) => s + parseFloat(i.taxable_value || 0), 0)
    const taxableReversed = returnItems.reduce((s, i) => {
      // Approx: refund_amount minus reversed taxes
      const refund = parseFloat(i.refund_amount || 0)
      const cg     = parseFloat(i.cgst_amount || 0)
      const sg     = parseFloat(i.sgst_amount || 0)
      return s + (refund - cg - sg)
    }, 0)
    return {
      cgstCollected, sgstCollected, cgstReversed, sgstReversed,
      taxableValue, taxableReversed,
      cgstNet: cgstCollected - cgstReversed,
      sgstNet: sgstCollected - sgstReversed,
      taxableNet: taxableValue - taxableReversed,
    }
  }, [billItems, returnItems])

  const payMethods = useMemo(() => {
    const totals = payments.reduce((acc, p) => {
      const k = p.method || 'unknown'
      acc[k] = (acc[k] || 0) + parseFloat(p.amount || 0)
      return acc
    }, {})
    return Object.entries(totals)
      .map(([method, amount]) => ({ method, amount, color: PAY_COLORS[method] || 'var(--text2)' }))
      .sort((a, b) => b.amount - a.amount)
  }, [payments])

  const dailySeries = useMemo(() => {
    const map = {}
    bills.forEach(b => {
      const d = b.bill_date
      if (!map[d]) map[d] = { date: d, revenue: 0, refunds: 0, cgst: 0, sgst: 0 }
      map[d].revenue += parseFloat(b.total_amount || 0)
    })
    returns.forEach(r => {
      const d = r.return_date
      if (!map[d]) map[d] = { date: d, revenue: 0, refunds: 0, cgst: 0, sgst: 0 }
      map[d].refunds += parseFloat(r.total_refund || 0)
    })
    // tax by day — needs join to bills.bill_date
    const billDateById = bills.reduce((acc, b) => { acc[b.id] = b.bill_date; return acc }, {})
    billItems.forEach(i => {
      const d = billDateById[i.bill_id]
      if (!d) return
      if (!map[d]) map[d] = { date: d, revenue: 0, refunds: 0, cgst: 0, sgst: 0 }
      map[d].cgst += parseFloat(i.cgst_amount || 0)
      map[d].sgst += parseFloat(i.sgst_amount || 0)
    })
    return Object.values(map).sort((a, b) => a.date.localeCompare(b.date))
      .map(r => ({ ...r, label: new Date(r.date).toLocaleDateString('en-IN', { day: '2-digit', month: 'short' }) }))
  }, [bills, billItems, returns])

  const taxByHsn = useMemo(() => {
    const map = {}
    billItems.forEach(i => {
      const hsn = i.products?.hsn_code || '— UNCATEGORIZED'
      if (!map[hsn]) map[hsn] = { hsn, taxable: 0, cgst: 0, sgst: 0, lines: 0 }
      map[hsn].taxable += parseFloat(i.taxable_value || 0)
      map[hsn].cgst    += parseFloat(i.cgst_amount || 0)
      map[hsn].sgst    += parseFloat(i.sgst_amount || 0)
      map[hsn].lines   += 1
    })
    returnItems.forEach(i => {
      const hsn = i.products?.hsn_code || '— UNCATEGORIZED'
      if (!map[hsn]) map[hsn] = { hsn, taxable: 0, cgst: 0, sgst: 0, lines: 0 }
      const refundCgst = parseFloat(i.cgst_amount || 0)
      const refundSgst = parseFloat(i.sgst_amount || 0)
      const refundTotal = parseFloat(i.refund_amount || 0)
      map[hsn].taxable -= (refundTotal - refundCgst - refundSgst)
      map[hsn].cgst -= refundCgst
      map[hsn].sgst -= refundSgst
    })
    return Object.values(map)
      .map(r => ({ ...r, total: r.cgst + r.sgst }))
      .sort((a, b) => b.total - a.total)
  }, [billItems, returnItems])

  const loyaltyStats = useMemo(() => {
    const earned   = loyalty.filter(l => l.entry_type === 'earn').reduce((s, l) => s + parseFloat(l.points_change || 0), 0)
    const redeemed = loyalty.filter(l => l.entry_type === 'redeem').reduce((s, l) => s + Math.abs(parseFloat(l.points_change || 0)), 0)
    const clawback = loyalty.filter(l => l.entry_type === 'return_penalty').reduce((s, l) => s + Math.abs(parseFloat(l.points_change || 0)), 0)
    const refund   = loyalty.filter(l => l.entry_type === 'return_refund').reduce((s, l) => s + parseFloat(l.points_change || 0), 0)
    return { earned, redeemed, clawback, refund, netEarned: earned - clawback, netRedeemed: redeemed - refund }
  }, [loyalty])

  // Balance sheet (all-time)
  const balanceSheet = useMemo(() => {
    const totalRevenue       = allBillItems.reduce((s, i) => s + parseFloat(i.line_total || 0), 0)
    const cogs               = allBillItems.reduce((s, i) => {
      const cost = parseFloat(i.products?.cost_price || 0)
      const base = parseFloat(i.base_units || 0)
      return s + cost * base
    }, 0)
    const grossProfit        = totalRevenue - cogs
    const grossMarginPct     = totalRevenue > 0 ? ((grossProfit / totalRevenue) * 100).toFixed(1) : '0.0'
    const totalPurchaseSpend = allPos.reduce((s, p) => s + parseFloat(p.total_amount || 0), 0)
    const totalSupplierOwed  = suppliers.reduce((s, x) => s + parseFloat(x.balance || 0), 0)
    const totalCustomerOwed  = creditCust.reduce((s, x) => s + Math.max(0, parseFloat(x.balance || 0)), 0)
    const totalStoreCredit   = creditCust.reduce((s, x) => s + Math.max(0, -parseFloat(x.balance || 0)), 0)
    const netPosition        = grossProfit - totalSupplierOwed + totalCustomerOwed - totalStoreCredit
    return { totalRevenue, cogs, grossProfit, grossMarginPct, totalPurchaseSpend, totalSupplierOwed, totalCustomerOwed, totalStoreCredit, netPosition }
  }, [allBillItems, allPos, suppliers, creditCust])

  const productMargins = useMemo(() => {
    const map = {}
    allBillItems.forEach(i => {
      const name = i.products?.name || 'Unknown'
      const brand = i.products?.brand || ''
      const sell = parseFloat(i.products?.base_price || 0)
      const cost = parseFloat(i.products?.cost_price || 0)
      if (!map[name]) map[name] = { name, brand, sell, cost, revenue: 0, cogs: 0, qty: 0 }
      map[name].revenue += parseFloat(i.line_total || 0)
      map[name].cogs    += cost * parseFloat(i.base_units || 0)
      map[name].qty     += parseFloat(i.qty || 0)
    })
    return Object.values(map)
      .map(p => ({ ...p, profit: p.revenue - p.cogs, marginPct: p.revenue > 0 ? ((p.revenue - p.cogs) / p.revenue * 100).toFixed(1) : '0.0' }))
      .sort((a, b) => b.profit - a.profit)
  }, [allBillItems])

  // Purchases (date-filtered)
  const purchase = useMemo(() => {
    const totalSpend = pos.reduce((s, p) => s + parseFloat(p.total_amount || 0), 0)
    const bySupplier = Object.values(pos.reduce((acc, p) => {
      const name = p.suppliers?.name || 'Unknown'
      acc[name] = acc[name] || { name, total: 0, orders: 0 }
      acc[name].total += parseFloat(p.total_amount || 0); acc[name].orders += 1
      return acc
    }, {})).sort((a, b) => b.total - a.total)
    const byProduct = Object.values(pos.flatMap(p => p.purchase_order_items || []).reduce((acc, item) => {
      const name = item.products?.name || 'Unknown'
      acc[name] = acc[name] || { name, brand: item.products?.brand || '', total: 0, qty: 0, unit: item.products?.base_unit || '' }
      acc[name].total += parseFloat(item.line_total || 0); acc[name].qty += parseFloat(item.qty_ordered || 0)
      return acc
    }, {})).sort((a, b) => b.total - a.total)
    const monthlySpend = Object.entries(pos.reduce((acc, p) => {
      const m = (p.received_date || '').slice(0, 7)
      acc[m] = (acc[m] || 0) + parseFloat(p.total_amount || 0); return acc
    }, {})).sort(([a], [b]) => a.localeCompare(b)).map(([month, total]) => ({
      label: new Date(month + '-01').toLocaleDateString('en-IN', { month: 'short', year: '2-digit' }), total,
    }))
    return { totalSpend, bySupplier, byProduct, monthlySpend }
  }, [pos])

  const exportGSTReport = () => {
      // 1. Combine Sales and Returns into a single CSV
      let combinedCsv = "--- B2C SALES (TABLE 7) ---\n";
      combinedCsv += "HSN Code,Qty Sold,Taxable Value (Rs),CGST (Rs),SGST (Rs),Total Tax (Rs)\n";
      const salesMap = {};
      billItems.forEach(i => {
        const hsn = i.products?.hsn_code || 'UNCATEGORIZED';
        if (!salesMap[hsn]) salesMap[hsn] = { qty: 0, taxable: 0, cgst: 0, sgst: 0, total: 0 };
        salesMap[hsn].qty += parseFloat(i.qty || 0);
        salesMap[hsn].taxable += parseFloat(i.taxable_value || 0);
        salesMap[hsn].cgst += parseFloat(i.cgst_amount || 0);
        salesMap[hsn].sgst += parseFloat(i.sgst_amount || 0);
      });
  
      Object.keys(salesMap).forEach(hsn => {
        const r = salesMap[hsn];
        r.total = r.cgst + r.sgst;
        combinedCsv += `"${hsn}",${r.qty},${r.taxable.toFixed(2)},${r.cgst.toFixed(2)},${r.sgst.toFixed(2)},${r.total.toFixed(2)}\n`;
      });
  
      combinedCsv += "\n--- CREDIT NOTES / RETURNS (TABLE 9) ---\n";
      combinedCsv += "HSN Code,Qty Returned,Refund Taxable (Rs),Refund CGST (Rs),Refund SGST (Rs)\n";
      const returnMap = {};
      returnItems.forEach(i => {
        const hsn = i.products?.hsn_code || 'UNCATEGORIZED';
        if (!returnMap[hsn]) returnMap[hsn] = { qty: 0, taxable: 0, cgst: 0, sgst: 0 };
        const cgst = parseFloat(i.cgst_amount || 0);
        const sgst = parseFloat(i.sgst_amount || 0);
        const totalRefund = parseFloat(i.refund_amount || 0);
        returnMap[hsn].qty += parseFloat(i.qty_returned || 0);
        returnMap[hsn].cgst += cgst;
        returnMap[hsn].sgst += sgst;
        returnMap[hsn].taxable += (totalRefund - cgst - sgst);
      });
  
      if (Object.keys(returnMap).length === 0) {
        combinedCsv += "No returns in this period\n";
      } else {
        Object.keys(returnMap).forEach(hsn => {
          const r = returnMap[hsn];
          combinedCsv += `"${hsn}",${r.qty},${r.taxable.toFixed(2)},${r.cgst.toFixed(2)},${r.sgst.toFixed(2)}\n`;
        });
      }
  
      // 3. Trigger Download
      const downloadCsv = (content, filename) => {
        const blob = new Blob([content], { type: 'text/csv;charset=utf-8;' });
        const link = document.createElement("a");
        link.href = URL.createObjectURL(blob);
        link.download = filename;
        document.body.appendChild(link);
        link.click();
        document.body.removeChild(link);
      };
  
      downloadCsv(combinedCsv, `GST_Report_${dateFrom}_to_${dateTo}.csv`);
    };

  async function openPreview(billId) {
    const { data: bill } = await supabase.from('bills')
      .select('*, customers(name), bill_items(*, products(name, hsn_code)), payments(*)')
      .eq('id', billId).single()
    if (bill) setPreviewBill(bill)
  }

  // Quick date presets
  const datePresets = [
    { label: 'Today',     fn: () => { const d = new Date().toISOString().slice(0, 10); setDateFrom(d); setDateTo(d) } },
    { label: 'This Week', fn: () => { const n = new Date(); const day = n.getDay() || 7; n.setDate(n.getDate() - day + 1); setDateFrom(n.toISOString().slice(0, 10)); setDateTo(new Date().toISOString().slice(0, 10)) } },
    { label: 'This Month',fn: () => { const n = new Date(); setDateFrom(n.toISOString().slice(0, 7) + '-01'); setDateTo(new Date().toISOString().slice(0, 10)) } },
    { label: 'Last 30d',  fn: () => { const n = new Date(); n.setDate(n.getDate() - 30); setDateFrom(n.toISOString().slice(0, 10)); setDateTo(new Date().toISOString().slice(0, 10)) } },
    { label: 'This Year', fn: () => { const y = new Date().getFullYear(); setDateFrom(`${y}-04-01`); setDateTo(new Date().toISOString().slice(0, 10)) } },
  ]

  const dateBar = (
    <Card style={{ padding: '12px 16px', marginBottom: 20 }}>
      <div style={{ display: 'flex', gap: 12, alignItems: 'center', flexWrap: 'wrap' }}>
        <div style={{ display: 'flex', gap: 8, alignItems: 'center', background: 'var(--bg)', padding: '6px 12px', borderRadius: 8, border: '1px solid var(--border)' }}>
          <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', letterSpacing: 0.5 }}>FROM</span>
          <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)}
            style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 600, outline: 'none', color: 'var(--text)' }} />
          <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', marginLeft: 6 }}>TO</span>
          <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)}
            style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 600, outline: 'none', color: 'var(--text)' }} />
        </div>
        {datePresets.map(p => (
          <Btn key={p.label} variant="ghost" size="sm" onClick={p.fn}>{p.label}</Btn>
        ))}
        {loading && <Spinner size={18} />}
        <span style={{ marginLeft: 'auto', fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>
          {gross.billCount} bills · {returns.length} returns
        </span>
      </div>
    </Card>
  )

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Reports" sub="Comprehensive sales, GST and balance dashboard" />

      <div style={{ display: 'flex', gap: 4, background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, padding: 4, marginBottom: 20, width: 'fit-content' }}>
        {[
          { id: 'overview',  label: '📊 Overview' },
          { id: 'gst',       label: '🧾 GST' },
          { id: 'balance',   label: '⚖️ Balance Sheet' },
          { id: 'purchases', label: '🚚 Purchases' },
        ].map(t => (
          <button key={t.id} onClick={() => setTab(t.id)} style={{
            padding: '8px 18px', borderRadius: 7, border: 'none',
            background: tab === t.id ? 'var(--ink)' : 'transparent',
            color: tab === t.id ? '#fff' : 'var(--text2)',
            cursor: 'pointer', fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700,
          }}>{t.label}</button>
        ))}
      </div>

      {tab !== 'balance' && tab !== 'purchases' && dateBar}

      {/* ════════════════ OVERVIEW TAB ════════════════ */}
      {tab === 'overview' && (
        <div>
          {/* Hero KPIs */}
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 20 }}>
            <StatTile label="Gross Revenue"  value={fmt(gross.grossRevenue)} sub={`${gross.billCount} bills · avg ${fmt(gross.avgBill)}`} color="var(--green)" icon="💰" />
            <StatTile label="Returns Impact" value={`− ${fmt(gross.totalRefunds)}`} sub={`${returns.length} return tx`}                color="var(--red)"   icon="↩" />
            <StatTile label="Net Revenue"    value={fmt(gross.netRevenue)} sub={`After refunds`}                                       color="var(--accent)" icon="📈" />
            <StatTile label="Discounts Given" value={`− ${fmt(gross.totalDiscount)}`} sub={`Manual + loyalty`}                          color="var(--amber)" icon="🏷" />
          </div>

          {/* Daily revenue chart */}
          <Card style={{ padding: '18px 22px', marginBottom: 20 }}>
            <SectionTitle title="Daily Revenue & Refund Flow" sub="Bars = revenue / refunds | bigger gap means a lossy day" />
            {dailySeries.length === 0
              ? <div style={{ padding: 40, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No sales in this period</div>
              : <ResponsiveContainer width="100%" height={240}>
                  <BarChart data={dailySeries} barSize={14}>
                    <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} />
                    <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                    <Tooltip contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13 }} formatter={v => fmt(v)} />
                    <Legend wrapperStyle={{ fontSize: 12 }} />
                    <Bar dataKey="revenue" name="Revenue" fill="var(--green)" radius={[4, 4, 0, 0]} />
                    <Bar dataKey="refunds" name="Refunds" fill="var(--red)"   radius={[4, 4, 0, 0]} />
                  </BarChart>
                </ResponsiveContainer>
            }
          </Card>

          {/* Payment split + loyalty side-by-side */}
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 16, marginBottom: 20 }}>
            <Card style={{ padding: '18px 22px' }}>
              <SectionTitle title="Sales by Payment Method" sub="Cash / UPI / Bank / Cheque / Credit" />
              {payMethods.length === 0
                ? <div style={{ padding: 40, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No payments</div>
                : <>
                    <ResponsiveContainer width="100%" height={170}>
                      <PieChart>
                        <Pie data={payMethods} dataKey="amount" nameKey="method" cx="50%" cy="50%" innerRadius={48} outerRadius={72} paddingAngle={3}>
                          {payMethods.map((p, i) => <Cell key={i} fill={p.color} />)}
                        </Pie>
                        <Tooltip formatter={v => fmt(v)} contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13 }} />
                      </PieChart>
                    </ResponsiveContainer>
                    <div style={{ display: 'flex', flexDirection: 'column', gap: 6, marginTop: 4 }}>
                      {payMethods.map(p => (
                        <div key={p.method} style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', fontSize: 13 }}>
                          <span style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                            <span style={{ width: 10, height: 10, borderRadius: 2, background: p.color }} />
                            <span style={{ fontWeight: 700, textTransform: 'uppercase', fontSize: 12 }}>{p.method}</span>
                          </span>
                          <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(p.amount)}</span>
                        </div>
                      ))}
                    </div>
                  </>
              }
            </Card>

            <Card style={{ padding: '18px 22px' }}>
              <SectionTitle title="Loyalty Health" sub="Awarded vs redeemed in this window" />
              <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12, marginBottom: 16 }}>
                <div style={{ background: 'var(--green-bg)', borderRadius: 10, padding: '14px 16px', borderLeft: '4px solid var(--green)' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1 }}>Awarded</div>
                  <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: 'var(--green)' }}>{Math.round(loyaltyStats.earned)}</div>
                  <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>Net after clawback: <b>{Math.round(loyaltyStats.netEarned)}</b></div>
                </div>
                <div style={{ background: 'var(--amber-bg)', borderRadius: 10, padding: '14px 16px', borderLeft: '4px solid var(--amber)' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1 }}>Redeemed</div>
                  <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: 'var(--amber)' }}>{Math.round(loyaltyStats.redeemed)}</div>
                  <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>Net after refund: <b>{Math.round(loyaltyStats.netRedeemed)}</b></div>
                </div>
              </div>
              <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, lineHeight: 1.6, padding: '10px 12px', background: 'var(--bg3)', borderRadius: 8 }}>
                Refunded earn-points clawed back: <b style={{ color: 'var(--red)' }}>{Math.round(loyaltyStats.clawback)}</b><br/>
                Redeemed-points refunded back to customer: <b style={{ color: 'var(--green)' }}>{Math.round(loyaltyStats.refund)}</b>
              </div>
            </Card>
          </div>
        </div>
      )}

      {/* ════════════════ GST TAB ════════════════ */}
      {tab === 'gst' && (
        <div>
          {/* Tax KPIs — collected vs reversed */}
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 20 }}>
            <StatTile label="Total Taxable Value" value={fmt(tax.taxableNet)} sub={`Gross ${fmt(tax.taxableValue)} − Returns ${fmt(tax.taxableReversed)}`} color="var(--accent)" icon="₹" />
            <StatTile label="CGST Collected (Net)" value={fmt(tax.cgstNet)} sub={`Collected ${fmt(tax.cgstCollected)} − Reversed ${fmt(tax.cgstReversed)}`} color="var(--blue)"   icon="🅒" />
            <StatTile label="SGST Collected (Net)" value={fmt(tax.sgstNet)} sub={`Collected ${fmt(tax.sgstCollected)} − Reversed ${fmt(tax.sgstReversed)}`} color="var(--green)"  icon="🅢" />
            <StatTile label="Total GST (Net)"      value={fmt(tax.cgstNet + tax.sgstNet)} sub="Payable to government" color="var(--ink)" icon="📋" />
          </div>

          {/* CGST vs SGST visual split */}
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 16, marginBottom: 20 }}>
            <Card style={{ padding: '20px 24px' }}>
              <SectionTitle title="CGST vs SGST" sub="They should match perfectly — they're computed at the same rate" />
              <ResponsiveContainer width="100%" height={200}>
                <BarChart data={[
                  { label: 'Collected', CGST: tax.cgstCollected, SGST: tax.sgstCollected },
                  { label: 'Reversed (returns)', CGST: tax.cgstReversed, SGST: tax.sgstReversed },
                  { label: 'Net (payable)', CGST: tax.cgstNet, SGST: tax.sgstNet },
                ]} barSize={28}>
                  <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} />
                  <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                  <Tooltip formatter={v => fmt(v)} contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10 }} />
                  <Legend wrapperStyle={{ fontSize: 12 }} />
                  <Bar dataKey="CGST" fill="var(--blue)"  radius={[6, 6, 0, 0]} />
                  <Bar dataKey="SGST" fill="var(--green)" radius={[6, 6, 0, 0]} />
                </BarChart>
              </ResponsiveContainer>
              {Math.abs(tax.cgstNet - tax.sgstNet) > 0.01 && (
                <div style={{ marginTop: 8, fontSize: 12, color: 'var(--red)', fontWeight: 700, textAlign: 'center' }}>
                  ⚠ CGST ≠ SGST. Diff: {fmt(Math.abs(tax.cgstNet - tax.sgstNet))} — investigate.
                </div>
              )}
            </Card>

            <Card style={{ padding: '20px 24px' }}>
              <SectionTitle title="Daily Tax Trend" />
              {dailySeries.length === 0
                ? <div style={{ padding: 40, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                : <ResponsiveContainer width="100%" height={200}>
                    <BarChart data={dailySeries} barSize={10}>
                      <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} />
                      <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                      <Tooltip formatter={v => fmt(v)} contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10 }} />
                      <Legend wrapperStyle={{ fontSize: 12 }} />
                      <Bar dataKey="cgst" name="CGST" fill="var(--blue)"  radius={[3, 3, 0, 0]} />
                      <Bar dataKey="sgst" name="SGST" fill="var(--green)" radius={[3, 3, 0, 0]} />
                    </BarChart>
                  </ResponsiveContainer>
              }
            </Card>
          </div>

          {/* HSN-wise breakdown */}
          <Card>
            <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
              <div>
                <div style={{ fontWeight: 800, fontSize: 15 }}>HSN-wise Tax Breakdown</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>
                  Negative tax row means more was reversed than collected this period (e.g. returns from a previous window).
                </div>
              </div>
              <Btn onClick={exportGSTReport} style={{ background: 'var(--green)', color: 'white', padding: '6px 12px' }}>
                📥 Download Excel for CA
              </Btn>
            </div>
            <Table
              columns={[
                { key: 'hsn', label: 'HSN Code', mono: true, bold: true },
                { key: 'lines', label: 'Lines', right: true, dim: true },
                { key: 'taxable', label: 'Taxable Value', right: true, mono: true, render: r => fmt(r.taxable) },
                { key: 'cgst', label: 'CGST (Net)', right: true, mono: true, render: r => <span style={{ color: r.cgst < 0 ? 'var(--red)' : 'var(--blue)', fontWeight: 800 }}>{fmt(r.cgst)}</span> },
                { key: 'sgst', label: 'SGST (Net)', right: true, mono: true, render: r => <span style={{ color: r.sgst < 0 ? 'var(--red)' : 'var(--green)', fontWeight: 800 }}>{fmt(r.sgst)}</span> },
                { key: 'total', label: 'Total Tax', right: true, mono: true, bold: true, render: r => fmt(r.total) },
              ]}
              rows={taxByHsn}
              emptyMsg="No taxed sales in this period"
            />
          </Card>

          {/* Returns ledger */}
          <Card style={{ marginTop: 20 }}>
            <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)' }}>
              <div style={{ fontWeight: 800, fontSize: 15 }}>Return Transactions</div>
              <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>
                Each return reverses the bill's per-line CGST/SGST proportionally — net tax above already reflects this.
              </div>
            </div>
            <Table
              columns={[
                { key: 'return_date', label: 'Date', dim: true },
                { key: 'bill_number', label: 'Bill', mono: true, render: r => r.bills?.bill_number || '—' },
                { key: 'total_refund', label: 'Refunded', right: true, mono: true, render: r => <span style={{ color: 'var(--red)', fontWeight: 800 }}>{fmt(r.total_refund)}</span> },
                { key: 'notes', label: 'Notes', dim: true, render: r => r.notes || '—' },
                { key: 'preview', label: '', render: r => <Btn size="sm" variant="ghost" onClick={() => openPreview(r.bill_id)}>👁 Preview Bill</Btn> },
              ]}
              rows={returns}
              emptyMsg="No returns in this period"
            />
          </Card>
        </div>
      )}

      {/* ════════════════ BALANCE SHEET TAB ════════════════ */}
      {tab === 'balance' && (
        <div>
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 20 }}>
            <StatTile label="Total Sales (All Time)"     value={fmt(balanceSheet.totalRevenue)}     sub={`From ${allBillItems.length} line items`} color="var(--green)" />
            <StatTile label="Total Purchases (All Time)" value={fmt(balanceSheet.totalPurchaseSpend)} sub={`${allPos.length} POs received`} color="var(--red)" />
            <StatTile label="Gross Profit (Cost-based)"  value={fmt(balanceSheet.grossProfit)}      sub={`Margin ${balanceSheet.grossMarginPct}%`} color={balanceSheet.grossProfit >= 0 ? 'var(--blue)' : 'var(--red)'} />
          </div>

          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 16, marginBottom: 20 }}>
            <Card style={{ padding: '20px 24px' }}>
              <SectionTitle title="Supplier Payables" right={<span style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--red)' }}>{fmt(balanceSheet.totalSupplierOwed)}</span>} />
              {suppliers.filter(s => s.balance > 0).length === 0
                ? <div style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 13 }}>✓ No outstanding payables</div>
                : suppliers.filter(s => s.balance > 0).sort((a, b) => b.balance - a.balance).map(s => (
                  <div key={s.id} style={{ display: 'flex', justifyContent: 'space-between', padding: '8px 0', borderBottom: '1px solid var(--border)', fontSize: 13 }}>
                    <span style={{ fontWeight: 700 }}>{s.name}</span>
                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: 'var(--red)' }}>{fmt(s.balance)}</span>
                  </div>
                ))
              }
            </Card>

            <Card style={{ padding: '20px 24px' }}>
              <SectionTitle title="Customer Receivables / Store Credit" right={<div style={{ display: 'flex', gap: 14 }}>
                <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700 }}>Owed: <b style={{ color: 'var(--amber)', fontFamily: 'var(--mono)' }}>{fmt(balanceSheet.totalCustomerOwed)}</b></span>
                <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700 }}>Store Cr: <b style={{ color: 'var(--blue)', fontFamily: 'var(--mono)' }}>{fmt(balanceSheet.totalStoreCredit)}</b></span>
              </div>} />
              {creditCust.filter(c => c.balance !== 0).length === 0
                ? <div style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 13 }}>✓ All customer accounts at zero balance</div>
                : creditCust.filter(c => c.balance !== 0).sort((a, b) => Math.abs(b.balance) - Math.abs(a.balance)).slice(0, 12).map(c => (
                  <div key={c.id} style={{ display: 'flex', justifyContent: 'space-between', padding: '8px 0', borderBottom: '1px solid var(--border)', fontSize: 13 }}>
                    <span style={{ fontWeight: 700 }}>{c.name}</span>
                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: c.balance > 0 ? 'var(--amber)' : 'var(--blue)' }}>
                      {c.balance > 0 ? `+${fmt(c.balance)}` : `−${fmt(Math.abs(c.balance))} (cr)`}
                    </span>
                  </div>
                ))
              }
            </Card>
          </div>

          <Card style={{ padding: '20px 28px', marginBottom: 20, background: 'var(--ink)', border: 'none' }}>
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(5,1fr)', gap: 16 }}>
              {[
                { l: 'Gross Profit',       v: fmt(balanceSheet.grossProfit),       c: balanceSheet.grossProfit >= 0 ? '#6ee7b7' : '#fca5a5' },
                { l: 'Less: Suppliers',    v: `− ${fmt(balanceSheet.totalSupplierOwed)}`, c: '#fca5a5' },
                { l: 'Add: Customer Due',  v: `+ ${fmt(balanceSheet.totalCustomerOwed)}`, c: '#fde68a' },
                { l: 'Less: Store Credit', v: `− ${fmt(balanceSheet.totalStoreCredit)}`, c: '#fca5a5' },
                { l: 'Net Position',       v: fmt(balanceSheet.netPosition),       c: balanceSheet.netPosition >= 0 ? '#6ee7b7' : '#fca5a5', big: true },
              ].map(s => (
                <div key={s.l}>
                  <div style={{ fontSize: 10, color: 'rgba(255,255,255,0.5)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>{s.l}</div>
                  <div style={{ fontFamily: 'var(--mono)', fontSize: s.big ? 24 : 18, fontWeight: 900, color: s.c }}>{s.v}</div>
                </div>
              ))}
            </div>
          </Card>

          <Card>
            <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)' }}>
              <div style={{ fontWeight: 800, fontSize: 15 }}>Product Profit Margins (All-time)</div>
              <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>
                Cost-based — uses current cost_price × units sold.
              </div>
            </div>
            <Table
              columns={[
                { key: 'name', label: 'Product', render: r => (
                  <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                )},
                { key: 'sell',     label: 'Sell',     right: true, mono: true, render: r => fmt(r.sell) },
                { key: 'cost',     label: 'Cost',     right: true, mono: true, dim: true, render: r => fmt(r.cost) },
                { key: 'qty',      label: 'Qty Sold', right: true, mono: true, dim: true, render: r => r.qty },
                { key: 'revenue',  label: 'Revenue',  right: true, mono: true, render: r => fmt(r.revenue) },
                { key: 'profit',   label: 'Profit',   right: true, bold: true, mono: true, render: r => <span style={{ color: r.profit >= 0 ? 'var(--green)' : 'var(--red)' }}>{fmt(r.profit)}</span> },
                { key: 'marginPct',label: 'Margin %', right: true, render: r => {
                  const pct = parseFloat(r.marginPct)
                  const c = pct >= 20 ? 'var(--green)' : pct >= 10 ? 'var(--amber)' : 'var(--red)'
                  return (
                    <div style={{ display: 'flex', alignItems: 'center', gap: 8, justifyContent: 'flex-end' }}>
                      <div style={{ width: 50, height: 5, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                        <div style={{ height: '100%', background: c, borderRadius: 4, width: `${Math.min(Math.max(pct, 0), 100)}%` }} />
                      </div>
                      <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: c, minWidth: 36 }}>{r.marginPct}%</span>
                    </div>
                  )
                }},
              ]}
              rows={productMargins}
              emptyMsg="No sales data yet"
            />
          </Card>
        </div>
      )}

      {/* ════════════════ PURCHASES TAB ════════════════ */}
      {tab === 'purchases' && (
        <div>
          <Card style={{ padding: '12px 16px', marginBottom: 20 }}>
            <div style={{ display: 'flex', gap: 12, alignItems: 'center', flexWrap: 'wrap' }}>
              <div style={{ display: 'flex', gap: 8, alignItems: 'center', background: 'var(--bg)', padding: '6px 12px', borderRadius: 8, border: '1px solid var(--border)' }}>
                <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)' }}>FROM</span>
                <input type="date" value={poDateFrom} onChange={e => setPoDateFrom(e.target.value)}
                  style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 600, outline: 'none', color: 'var(--text)' }} />
                <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', marginLeft: 6 }}>TO</span>
                <input type="date" value={poDateTo} onChange={e => setPoDateTo(e.target.value)}
                  style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 600, outline: 'none', color: 'var(--text)' }} />
              </div>
            </div>
          </Card>

          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 20 }}>
            <StatTile label="Total Spend"       value={fmt(purchase.totalSpend)} color="var(--red)" />
            <StatTile label="POs Received"      value={pos.length}              color="var(--blue)" />
            <StatTile label="Suppliers Used"    value={purchase.bySupplier.length} color="var(--green)" />
          </div>

          <div style={{ display: 'grid', gridTemplateColumns: '1fr 320px', gap: 20, marginBottom: 20 }}>
            <Card style={{ padding: '18px 22px' }}>
              <SectionTitle title="Monthly Spend" />
              {purchase.monthlySpend.length === 0
                ? <div style={{ padding: 40, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                : <ResponsiveContainer width="100%" height={200}>
                    <BarChart data={purchase.monthlySpend} barSize={28}>
                      <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} />
                      <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                      <Tooltip formatter={v => fmt(v)} contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10 }} />
                      <Bar dataKey="total" fill="var(--blue)" radius={[6, 6, 0, 0]} />
                    </BarChart>
                  </ResponsiveContainer>
              }
            </Card>
            <Card style={{ padding: '18px 22px' }}>
              <SectionTitle title="By Supplier" />
              {purchase.bySupplier.map(s => (
                <div key={s.name} style={{ marginBottom: 12 }}>
                  <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4 }}>
                    <span style={{ fontSize: 13, fontWeight: 700 }}>{s.name}</span>
                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, fontSize: 13 }}>{fmt(s.total)}</span>
                  </div>
                  <div style={{ height: 6, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                    <div style={{ height: '100%', background: 'var(--blue)', borderRadius: 4, width: `${(s.total / (purchase.bySupplier[0]?.total || 1)) * 100}%` }} />
                  </div>
                </div>
              ))}
            </Card>
          </div>

          <Card>
            <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', fontWeight: 800, fontSize: 15 }}>Spend by Product</div>
            <Table
              columns={[
                { key: 'name', label: 'Product', render: r => (
                  <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                )},
                { key: 'qty',   label: 'Qty Bought', right: true, mono: true, render: r => `${r.qty} ${r.unit}s` },
                { key: 'total', label: 'Total Spent', right: true, mono: true, bold: true, render: r => fmt(r.total) },
              ]}
              rows={purchase.byProduct}
              emptyMsg="No purchase data for this period"
            />
          </Card>
        </div>
      )}

      {/* Bill preview modal — used from GST returns table */}
      <Modal open={!!previewBill} onClose={() => setPreviewBill(null)} title={`Bill — ${previewBill?.bill_number}`} width={520}>
        {previewBill && (
          <div>
            <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 14, fontSize: 13 }}>
              <span>{previewBill.customers?.name || 'Walk-in'}</span>
              <span style={{ fontFamily: 'var(--mono)' }}>{new Date(previewBill.created_at || previewBill.bill_date).toLocaleString()}</span>
            </div>
            <Table
              columns={[
                { key: 'name',     label: 'Item',    render: r => r.products?.name },
                { key: 'hsn_code', label: 'HSN',     mono: true, render: r => r.products?.hsn_code || '—' },
                { key: 'qty',      label: 'Qty',     right: true, render: r => `${r.qty} ${r.sale_unit}` },
                { key: 'cgst_amount', label: 'CGST',  right: true, mono: true, render: r => fmt(r.cgst_amount) },
                { key: 'sgst_amount', label: 'SGST',  right: true, mono: true, render: r => fmt(r.sgst_amount) },
                { key: 'line_total',  label: 'Total', right: true, mono: true, bold: true, render: r => fmt(r.line_total) },
              ]}
              rows={previewBill.bill_items || []}
            />
            <div style={{ marginTop: 14, display: 'flex', justifyContent: 'space-between', borderTop: '2px solid var(--ink)', paddingTop: 10, fontWeight: 900, fontSize: 16 }}>
              <span>TOTAL</span>
              <span style={{ fontFamily: 'var(--mono)' }}>{fmt(previewBill.total_amount)}</span>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}

export default Reports
