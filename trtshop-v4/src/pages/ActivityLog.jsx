// ActivityLog — System audit log
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Modal, Badge, fmt, PageHeader, Table, Spinner } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'

function ActivityLog() {
  const [logs, setLogs] = useState([])
  const [loading, setLoading] = useState(true)
  const [search, setSearch] = useState('')
  const [type, setType] = useState('all')
  const [previewNote, setPreviewNote] = useState(null)
  const [previewBill, setPreviewBill] = useState(null)

  const today = new Date().toISOString().split('T')[0]
  const [dateFrom, setDateFrom] = useState(today)
  const [dateTo, setDateTo] = useState(today)

  useEffect(() => { load() }, [dateFrom, dateTo])

  function normalizeType(entry) {
    if (entry.entryKind === 'stock') return 'stock'
    if (entry.entryKind === 'cash') return 'cash'
    if (entry.entryKind === 'digital') return 'bill' // Group digital payments under bill for clarity
    const entity = (entry.entityType || '').toLowerCase()
    if (entity.includes('purchase')) return 'po'
    if (entity.includes('bill')) return 'bill'
    if (entity.includes('customer')) return 'customer'
    if (entity.includes('supplier')) return 'supplier'
    if (entity.includes('user')) return 'user'
    return 'other'
  }

  function parseDetailsText(details) {
    if (!details) return ''
    if (typeof details === 'string') return details
    if (typeof details !== 'object') return String(details)
    const chunks = []
    if (details.register_name) chunks.push(`counter: ${details.register_name}`)
    if (details.bill_number) chunks.push(`bill ${details.bill_number}`)
    if (details.customer_name) chunks.push(`customer ${details.customer_name}`)
    if (details.pay_method) chunks.push(`method ${String(details.pay_method).toUpperCase()}`)
    if (details.manual_discount) chunks.push(`manual ${fmt(details.manual_discount)}`)
    if (details.loyalty_discount) chunks.push(`loyalty disc ${fmt(details.loyalty_discount)}`)
    if (details.loyalty_points_redeemed) chunks.push(`points used ${fmt(details.loyalty_points_redeemed)}`)
    if (details.total_refund) chunks.push(`refund ${fmt(details.total_refund)}`)
    if (details.refund_method) chunks.push(`via ${details.refund_method}`)
    if (details.points_clawed_back) chunks.push(`clawback ${fmt(details.points_clawed_back)} pts`)
    if (!chunks.length) return JSON.stringify(details)
    return chunks.join(' · ')
  }

  async function load() {
    setLoading(true)

    let stockQ = supabase
      .from('stock_movements')
      .select('id,created_at,movement_type,quantity_change,notes,reference_id,reference_type,products(name, brand),operator:profiles!stock_movements_created_by_fkey(username, full_name)')
      .order('created_at', { ascending: false })
      .limit(400)

    let activityQ = supabase
      .from('activity_log')
      .select('id,created_at,action,entity_type,entity_id,details,old_values,new_values,actor:profiles!activity_log_user_id_fkey(username, full_name)')
      .order('created_at', { ascending: false })
      .limit(400)

    let creditQ = supabase
      .from('credit_ledger')
      .select('id,created_at,entry_type,amount,notes,bill_id,customer_id,reference_number,created_by,customers(name)')
      .order('created_at', { ascending: false })
      .limit(400)

    let supplierQ = supabase
      .from('supplier_ledger')
      .select('id,created_at,entry_type,amount,notes,supplier_id,reference_number,created_by,suppliers(name)')
      .order('created_at', { ascending: false })
      .limit(400)

    let paymentQ = supabase
      .from('payments')
      .select('id,created_at,bill_id,method,amount,reference_number')
      .order('created_at', { ascending: false })
      .limit(400)

    let cashQ = supabase
      .from('cash_movements')
      .select('id,created_at,movement_at,direction,amount,source_type,source_id,payment_method,reference_number,details,recorded_by,session_id,cash_sessions(register_name)')
      .order('created_at', { ascending: false })
      .limit(400)

    if (dateFrom) {
      stockQ = stockQ.gte('created_at', `${dateFrom}T00:00:00`)
      activityQ = activityQ.gte('created_at', `${dateFrom}T00:00:00`)
      creditQ = creditQ.gte('created_at', `${dateFrom}T00:00:00`)
      supplierQ = supplierQ.gte('created_at', `${dateFrom}T00:00:00`)
      paymentQ = paymentQ.gte('created_at', `${dateFrom}T00:00:00`)
      cashQ = cashQ.gte('created_at', `${dateFrom}T00:00:00`)
    }
    if (dateTo) {
      stockQ = stockQ.lte('created_at', `${dateTo}T23:59:59`)
      activityQ = activityQ.lte('created_at', `${dateTo}T23:59:59`)
      creditQ = creditQ.lte('created_at', `${dateTo}T23:59:59`)
      supplierQ = supplierQ.lte('created_at', `${dateTo}T23:59:59`)
      paymentQ = paymentQ.lte('created_at', `${dateTo}T23:59:59`)
      cashQ = cashQ.lte('created_at', `${dateTo}T23:59:59`)
    }

    const [stockRes, activityRes, creditRes, supplierRes, paymentRes, cashRes] = await Promise.all([stockQ, activityQ, creditQ, supplierQ, paymentQ, cashQ])

    const createdByIds = [...new Set([
      ...(creditRes.data || []).map(r => r.created_by).filter(Boolean),
      ...(supplierRes.data || []).map(r => r.created_by).filter(Boolean),
      ...(cashRes.data || []).map(r => r.recorded_by || r.created_by).filter(Boolean),
    ])]
    let userMap = {}
    if (createdByIds.length) {
      const { data: users } = await supabase.from('profiles').select('id,username,full_name').in('id', createdByIds)
      userMap = (users || []).reduce((acc, u) => { acc[u.id] = u; return acc }, {})
    }

    const stockRows = (stockRes.data || []).map(r => ({
      id: `stock-${r.id}`,
      created_at: r.created_at,
      entryKind: 'stock',
      typeLabel: r.movement_type,
      entityType: 'stock',
      entityId: r.reference_id || null,
      title: r.products?.name || 'Unknown Product',
      subtitle: r.products?.brand || '',
      changeValue: parseFloat(r.quantity_change || 0),
      operatorName: r.operator?.full_name || r.operator?.username || 'System',
      notes: r.notes || '',
      billId: r.reference_type === 'bill' ? r.reference_id : null,
    }))

    const activityRows = (activityRes.data || []).map(r => ({
      id: `audit-${r.id}`,
      created_at: r.created_at,
      entryKind: 'audit',
      typeLabel: r.action,
      entityType: r.entity_type || 'other',
      entityId: r.entity_id || null,
      title: `${r.action}`,
      subtitle: r.entity_type || '',
      changeValue: null,
      operatorName: r.actor?.full_name || r.actor?.username || 'System',
      notes: parseDetailsText(r.details),
      oldValues: r.old_values,
      newValues: r.new_values,
      billId: (r.entity_type === 'bill' || r.entity_type === 'bills') ? r.entity_id : null,
    }))

    const creditRows = (creditRes.data || []).map(r => {
      const isCollection = r.entry_type === 'credit'
      const amount = parseFloat(r.amount || 0)
      return {
        id: `cash-credit-${r.id}`,
        created_at: r.created_at,
        entryKind: 'cash',
        typeLabel: isCollection ? 'Customer Payment In' : 'Customer Credit Out',
        entityType: 'customer_payment',
        entityId: r.customer_id || null,
        title: r.customers?.name || 'Customer',
        subtitle: `Credit Ledger · ${r.entry_type}`,
        changeValue: isCollection ? amount : -amount,
        operatorName: userMap[r.created_by]?.full_name || userMap[r.created_by]?.username || 'System',
        notes: `${r.notes || ''}${r.reference_number ? ` · Ref: ${r.reference_number}` : ''}`.trim(),
        billId: r.bill_id || null,
      }
    })

    const supplierRows = (supplierRes.data || []).map(r => {
      const isPayout = r.entry_type === 'credit'
      const amount = parseFloat(r.amount || 0)
      return {
        id: `cash-supplier-${r.id}`,
        created_at: r.created_at,
        entryKind: 'cash',
        typeLabel: isPayout ? 'Supplier Payment Out' : 'Supplier Liability Raised',
        entityType: 'supplier_payment',
        entityId: r.supplier_id || null,
        title: r.suppliers?.name || 'Supplier',
        subtitle: `Supplier Ledger · ${r.entry_type}`,
        changeValue: -amount,
        operatorName: (userMap[r.created_by] || userMap[r.recorded_by])?.full_name || (userMap[r.created_by] || userMap[r.recorded_by])?.username || 'System',
        notes: `${r.notes || ''}${r.reference_number ? ` · Ref: ${r.reference_number}` : ''}`.trim(),
        billId: null,
      }
    })

    const paymentRows = (paymentRes.data || []).map(r => {
      const isCash = r.method === 'cash'
      const isCredit = r.method === 'credit'
      return {
        id: `cash-payment-${r.id}`,
        created_at: r.created_at,
        entryKind: isCash ? 'cash' : isCredit ? 'audit' : 'digital',
        typeLabel: `Bill Payment (${String(r.method || '').toUpperCase()})`,
        entityType: 'bill_payment',
        entityId: r.bill_id || null,
        title: `Bill #${r.bill_id}`,
        subtitle: 'Payments',
        changeValue: isCash ? parseFloat(r.amount || 0) : null,
        operatorName: 'System',
        notes: `${r.reference_number ? `Ref: ${r.reference_number}` : 'No reference'}`,
        billId: r.bill_id || null,
      }
    })

    const cashRows = (cashRes.data || []).map(r => {
      const amount = parseFloat(r.amount || 0)
      const isIn = r.direction === 'in'
      const regName = r.cash_sessions?.register_name ? ` — ${r.cash_sessions.register_name}` : ''
      return {
        id: `cash-counter-${r.id}`,
        created_at: r.created_at || r.movement_at,
        entryKind: 'cash',
        typeLabel: `Counter ${isIn ? 'IN' : 'OUT'} (${String(r.source_type || 'manual').replaceAll('_', ' ')})`,
        entityType: 'cash_counter',
        entityId: r.source_id || null,
        title: `Cash Counter${regName}`,
        subtitle: String(r.source_type || 'manual').replaceAll('_', ' '),
        changeValue: isIn ? amount : -amount,
        operatorName: userMap[r.recorded_by]?.full_name || userMap[r.recorded_by]?.username || 'System',
        notes: `${r.reference_number ? `Ref: ${r.reference_number} · ` : ''}${r.payment_method ? `Method: ${String(r.payment_method).toUpperCase()}` : 'Method: CASH'}`,
        billId: (r.source_type === 'bill_sale' || r.source_type === 'credit_bill_clear') ? r.source_id : null,
      }
    })

    setLogs([...stockRows, ...activityRows, ...creditRows, ...supplierRows, ...paymentRows, ...cashRows].sort((a, b) => new Date(b.created_at) - new Date(a.created_at)))
    setLoading(false)
  }

  const filtered = logs.filter(l => {
    const s = search.toLowerCase().trim()
    const typeKey = normalizeType(l)
    const haystack = [l.title, l.subtitle, l.notes, l.typeLabel, l.entityType, l.operatorName]
      .filter(Boolean)
      .join(' ')
      .toLowerCase()

    const matchesSearch = !s || haystack.includes(s)
    const matchesType = type === 'all' || typeKey === type
    return matchesSearch && matchesType
  })

  return (
    <div className="fade-up" style={{ padding: '0 0 40px 0' }}>
      
      {/* ── HEADER & FILTERS ── */}
      <div style={{ padding: '16px 24px', borderBottom: '1px solid var(--border)', background: 'var(--bg2)', display: 'flex', justifyContent: 'space-between', alignItems: 'center', sticky: 'top', zIndex: 10, position: 'sticky', top: 0 }}>
        <div>
          <h1 style={{ fontSize: '1.25rem', fontWeight: 600, margin: 0, color: 'var(--text)' }}>Activity Log</h1>
          <div style={{ fontSize: '0.8125rem', color: 'var(--text3)', marginTop: 2 }}>Full audit trail of all stock & system changes</div>
        </div>

        <div style={{ display: 'flex', gap: 12, alignItems: 'center' }}>
          <div style={{ position: 'relative', width: 220 }}>
            <span style={{ position: 'absolute', left: 12, top: '50%', transform: 'translateY(-50%)', opacity: 0.5 }}>🔍</span>
            <input
              value={search}
              onChange={e => setSearch(e.target.value)}
              placeholder="Search events..."
              style={{ width: '100%', padding: '8px 12px 8px 34px', background: 'var(--bg)', border: '1px solid var(--border)', borderRadius: 'var(--r)', fontSize: '0.875rem', outline: 'none', color: 'var(--text)' }}
            />
          </div>

          <div style={{ display: 'flex', alignItems: 'center', gap: 8, background: 'var(--bg)', padding: '6px 12px', borderRadius: 'var(--r)', border: '1px solid var(--border)' }}>
             <select value={type} onChange={e => setType(e.target.value)} style={{ border: 'none', background: 'none', fontSize: '0.875rem', outline: 'none', color: 'var(--text)', padding: 0, cursor: 'pointer', fontWeight: 500 }}>
                <option value="all">All Types</option>
                <option value="stock">Stock</option>
                <option value="cash">Cash / Ledger</option>
                <option value="po">PO Changes</option>
                <option value="bill">Bill Changes</option>
                <option value="customer">Customer Changes</option>
                <option value="supplier">Supplier Changes</option>
                <option value="user">User Changes</option>
             </select>
          </div>

          <div style={{ display: 'flex', alignItems: 'center', gap: 8, background: 'var(--bg)', padding: '6px 12px', borderRadius: 'var(--r)', border: '1px solid var(--border)' }}>
             <span style={{ fontSize: '0.75rem', fontWeight: 600, color: 'var(--text3)' }}>FROM</span>
             <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)} style={{ border: 'none', background: 'none', fontSize: '0.875rem', fontWeight: 500, outline: 'none', color: 'var(--text)' }} />
             <span style={{ fontSize: '0.75rem', fontWeight: 600, color: 'var(--text3)', marginLeft: 8 }}>TO</span>
             <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)} style={{ border: 'none', background: 'none', fontSize: '0.875rem', fontWeight: 500, outline: 'none', color: 'var(--text)' }} />
          </div>

          <Btn onClick={load} variant="soft" size="md">↻ Refresh</Btn>
        </div>
      </div>

      <div style={{ padding: '24px' }}>
        <Card style={{ background: 'var(--bg2)' }}>
          <Table
            loading={loading}
            columns={[
              { 
                key: 'created_at', 
                label: 'Timeline', 
                render: r => (
                  <div style={{ fontSize: '0.8125rem', whiteSpace: 'nowrap' }}>
                    <div style={{ fontWeight: 600, color: 'var(--text)' }}>{new Date(r.created_at).toLocaleDateString('en-IN', { day: '2-digit', month: 'short' })}</div>
                    <div style={{ fontSize: '0.6875rem', color: 'var(--text3)' }}>{new Date(r.created_at).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit', hour12: false })}</div>
                  </div>
                ) 
              },
              {
                key: 'event', label: 'Activity & Actor', bold: true, render: r => {
                  const t = normalizeType(r)
                  const color = t === 'stock' ? 'var(--blue)' : t === 'cash' ? 'var(--green)' : t === 'po' ? 'var(--amber)' : t === 'bill' ? 'var(--green)' : t === 'customer' ? 'var(--purple)' : t === 'supplier' ? 'var(--red)' : 'var(--text2)'
                  const opName = r.operatorName || 'System'
                  return (
                    <div style={{ minWidth: 160 }}>
                      <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                         <span style={{ fontSize: '9px', fontWeight: 800, color, border: `1px solid ${color}44`, padding: '1px 4px', borderRadius: 4, textTransform: 'uppercase' }}>{t}</span>
                         <span style={{ fontWeight: 600, fontSize: '0.875rem' }}>{r.title || '—'}</span>
                      </div>
                      <div style={{ display: 'flex', alignItems: 'center', gap: 4, marginTop: 4 }}>
                         <div style={{ width: 14, height: 14, borderRadius: 100, background: 'var(--bg3)', border: '1px solid var(--border)', fontSize: 8, display: 'flex', alignItems: 'center', justifyContent: 'center', color: 'var(--text3)' }}>{opName.charAt(0)}</div>
                         <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 500 }}>{opName}</span>
                         {r.subtitle && <span style={{ fontSize: 11, color: 'var(--text3)', opacity: 0.6 }}>· {r.subtitle}</span>}
                      </div>
                    </div>
                  )
                }
              },
              {
                key: 'change', label: 'Impact', right: true, render: r => {
                  const isCash = r.entryKind === 'cash'
                  const isStock = r.entryKind === 'stock'
                  if (!isCash && !isStock) return <span style={{ fontSize: 11, fontWeight: 600, color: 'var(--text2)', textTransform: 'uppercase' }}>{r.typeLabel}</span>
                  return (
                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 600, color: parseFloat(r.changeValue) > 0 ? 'var(--green)' : 'var(--red)', fontSize: '0.875rem' }}>
                      {parseFloat(r.changeValue) > 0 ? '+' : ''}
                      {isCash ? fmt(r.changeValue || 0) : (r.changeValue || 0)}
                    </span>
                  )
                }
              },
              { 
                key: 'notes', 
                label: 'Notes', 
                render: r => {
                  const note = r.notes || '—'
                  const isLong = note.length > 25
                  return (
                    <div 
                      onClick={() => isLong && setPreviewNote(note)}
                      style={{ 
                        fontSize: '0.8125rem', 
                        maxWidth: 150, 
                        whiteSpace: 'nowrap', 
                        overflow: 'hidden', 
                        textOverflow: 'ellipsis',
                        cursor: isLong ? 'pointer' : 'default',
                        color: isLong ? 'var(--accent)' : 'var(--text2)',
                        fontWeight: 500
                      }}
                      title={isLong ? 'Click to see full note' : ''}
                    >
                      {note}
                    </div>
                  )
                } 
              },
              {
                key: 'details', label: 'Details', right: true, render: r => {
                  const keys = [...new Set([...Object.keys(r.oldValues || {}), ...Object.keys(r.newValues || {})])]
                  const changes = keys.filter(k => (r.oldValues?.[k] !== r.newValues?.[k]) && !['updated_at', 'updated_by'].includes(k))
                  
                  return (
                    <div style={{ display: 'flex', alignItems: 'center', gap: 12, justifyContent: 'flex-end' }}>
                      {changes.length > 0 && (
                        <details style={{ cursor: 'pointer', textAlign: 'left' }}>
                          <summary style={{ fontSize: 11, fontWeight: 600, color: 'var(--accent)' }}>{changes.length} Δ</summary>
                          <div style={{ position: 'absolute', right: 40, marginTop: 6, zIndex: 50, minWidth: 200, padding: 8, background: 'var(--bg2)', borderRadius: 'var(--r)', border: '1px solid var(--border)', boxShadow: 'var(--shadow-lg)' }}>
                            {changes.map(k => (
                              <div key={k} style={{ fontSize: 10, lineHeight: 1.4, padding: '4px', borderBottom: '1px solid var(--border)' }}>
                                <div style={{ fontWeight: 600, color: 'var(--text2)', textTransform: 'uppercase', fontSize: 8 }}>{k.replaceAll('_', ' ')}</div>
                                <div style={{ display: 'flex', alignItems: 'center', gap: 4 }}>
                                   <span style={{ color: 'var(--red)', textDecoration: 'line-through', opacity: 0.6 }}>{String(r.oldValues?.[k] ?? 'None')}</span>
                                   <span>→</span>
                                   <span style={{ color: 'var(--green)', fontWeight: 600 }}>{String(r.newValues?.[k] ?? 'None')}</span>
                                </div>
                              </div>
                            ))}
                          </div>
                        </details>
                      )}
                      {r.billId && (
                        <Btn size="sm" variant="ghost" onClick={async () => {
                          const { data: bill } = await supabase.from('bills').select('*, bill_items(*, products(name))').eq('id', r.billId).single()
                          if (bill) {
                            setPreviewBill({
                              ...bill,
                              items: bill.bill_items.map(bi => ({ name: bi.products.name, qty: bi.qty, unit: bi.sale_unit, total: bi.line_total }))
                            })
                          }
                        }}>👁 View</Btn>
                      )}
                    </div>
                  )
                }
              },
            ]}
            rows={filtered}
            emptyMsg="No activity recorded"
          />
        </Card>
      </div>

      {/* Note Preview Modal */}
      <Modal open={!!previewNote} onClose={() => setPreviewNote(null)} title="Full Note" width={400}>
        <div style={{ padding: '2px 0 12px 0', fontSize: '0.875rem', lineHeight: 1.6, color: 'var(--text)', whiteSpace: 'pre-wrap', wordBreak: 'break-word' }}>
          {previewNote}
        </div>
      </Modal>

      {/* Bill Preview Modal (Reusing logic if possible, or simple view) */}
      <Modal open={!!previewBill} onClose={() => setPreviewBill(null)} title={`Bill Detail — ${previewBill?.bill_number}`} width={420}>
        {previewBill && (
          <div className="bill-preview">
            <div style={{ textAlign: 'center', marginBottom: 20 }}>
              <div style={{ fontWeight: 900, fontSize: 20 }}>SALE PREVIEW</div>
              <div style={{ color: 'var(--text3)', fontWeight: 600 }}>{new Date(previewBill.created_at).toLocaleString()}</div>
            </div>
            <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 8, fontSize: 14 }}>
              <span style={{ fontWeight: 700 }}>Bill #</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{previewBill.bill_number}</span>
            </div>
            <div style={{ marginBottom: 16, borderTop: '1px solid var(--border)', paddingTop: 10 }}>
              {previewBill.items?.map((it, i) => (
                <div key={i} style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4, fontSize: 13 }}>
                  <span>{it.qty} {it.unit} × {it.name}</span>
                  <span style={{ fontFamily: 'var(--mono)' }}>{fmt(it.total)}</span>
                </div>
              ))}
            </div>
            <div style={{ borderTop: '2.5px solid var(--ink)', paddingTop: 10, display: 'flex', justifyContent: 'space-between', fontWeight: 900, fontSize: 18 }}>
              <span>TOTAL</span>
              <span>{fmt(previewBill.total_amount)}</span>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}

// ══════════════════════════════════════════════════════════════
// RETURNS HISTORY — Tracking what and how many were returned
// ══════════════════════════════════════════════════════════════

export default ActivityLog
