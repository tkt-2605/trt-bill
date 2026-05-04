// StockLedger — Standalone stock movements page
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, fmt, PageHeader, Table, Spinner, Badge } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'

function StockLedger() {
  const [products, setProducts] = useState([])
  const [selected, setSelected] = useState(null)
  const [movements, setMovements] = useState([])
  const [loading, setLoading] = useState(false)
  const [search, setSearch] = useState('')

  useEffect(() => {
    supabase.from('v_current_stock').select('*').order('name')
      .then(({ data }) => setProducts(data || []))
  }, [])

  async function openLedger(product) {
    setSelected(product)
    setLoading(true)
    const { data } = await supabase
      .from('stock_movements')
      .select('*')
      .eq('product_id', product.id)
      .order('created_at', { ascending: false })
      .limit(100)
    setMovements(data || [])
    setLoading(false)
  }

  const filtered = products.filter(p => !search ||
    p.name.toLowerCase().includes(search.toLowerCase()) ||
    p.brand?.toLowerCase().includes(search.toLowerCase()))

  const typeColor = t => ({
    sale: 'var(--red)',
    purchase: 'var(--green)',
    adjustment: 'var(--blue)',
    return: 'var(--amber)',
  }[t] || 'var(--text2)')

  // Compute running balance (ascending order for running sum, then reverse)
  const withBalance = [...movements].reverse().reduce((acc, m, i) => {
    const prev = acc[i - 1]?.running ?? 0
    acc.push({ ...m, running: prev + parseFloat(m.quantity_change) })
    return acc
  }, []).reverse()

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Stock Ledger" sub="Full movement history per product" />

      <div style={{ display: 'grid', gridTemplateColumns: selected ? '320px 1fr' : '1fr', gap: 20 }}>
        {/* Product list */}
        <div>
          <div style={{ position: 'relative', marginBottom: 12 }}>
            <span style={{ position: 'absolute', left: 12, top: '50%', transform: 'translateY(-50%)' }}>🔍</span>
            <input value={search} onChange={e => setSearch(e.target.value)} placeholder="Search product…"
              style={{ width: '100%', padding: '10px 12px 10px 36px', background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)' }}
              onFocus={e => e.target.style.borderColor = 'var(--accent)'}
              onBlur={e => e.target.style.borderColor = 'var(--border)'}
            />
          </div>
          <Card>
            <div style={{ maxHeight: 600, overflowY: 'auto' }}>
              {filtered.map(p => (
                <div key={p.id} onClick={() => openLedger(p)} style={{
                  padding: '12px 16px', cursor: 'pointer', borderBottom: '1px solid var(--border)',
                  background: selected?.id === p.id ? 'var(--bg3)' : 'transparent',
                  borderLeft: selected?.id === p.id ? '3px solid var(--accent)' : '3px solid transparent',
                  transition: 'all 0.1s',
                }}>
                  <div style={{ fontWeight: 700, fontSize: 14 }}>{p.name}</div>
                  <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 3 }}>
                    <span style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{p.brand || p.base_unit}</span>
                    <span style={{
                      fontFamily: 'var(--mono)', fontSize: 13, fontWeight: 900,
                      color: p.stock_status === 'out' ? 'var(--red)' : p.stock_status === 'low' ? 'var(--amber)' : 'var(--green)'
                    }}>
                      {p.quantity_on_hand} {p.base_unit}s
                    </span>
                  </div>
                </div>
              ))}
              {filtered.length === 0 && <div style={{ padding: 24, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No products</div>}
            </div>
          </Card>
        </div>

        {/* Movement history */}
        {selected && (
          <div>
            <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 12 }}>
              <div>
                <div style={{ fontWeight: 900, fontSize: 18 }}>{selected.name}</div>
                <div style={{ fontSize: 13, color: 'var(--text3)', fontWeight: 600 }}>{selected.brand} · Current stock: <strong style={{ color: 'var(--ink)' }}>{selected.quantity_on_hand} {selected.base_unit}s</strong></div>
              </div>
              <Btn variant="ghost" size="sm" onClick={() => setSelected(null)}>✕ Close</Btn>
            </div>
            <Card>
              {loading
                ? <div style={{ padding: 40, display: 'flex', justifyContent: 'center' }}><Spinner size={28} /></div>
                : <Table
                  columns={[
                    { key: 'created_at', label: 'Date', nowrap: true, dim: true, render: r => new Date(r.created_at).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' }) },
                    {
                      key: 'movement_type', label: 'Type', render: r => (
                        <span style={{ background: typeColor(r.movement_type) + '18', color: typeColor(r.movement_type), borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 }}>
                          {r.movement_type}
                        </span>
                      )
                    },
                    {
                      key: 'quantity_change', label: 'Change', right: true, render: r => (
                        <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: parseFloat(r.quantity_change) > 0 ? 'var(--green)' : 'var(--red)' }}>
                          {parseFloat(r.quantity_change) > 0 ? '+' : ''}{r.quantity_change}
                        </span>
                      )
                    },
                    { key: 'running', label: 'Balance', right: true, mono: true, bold: true, render: r => r.running ?? '—' },
                    { key: 'reference_type', label: 'Ref', dim: true, render: r => r.reference_type || '—' },
                    { key: 'notes', label: 'Notes', dim: true, render: r => r.notes || '—' },
                  ]}
                  rows={withBalance}
                  emptyMsg="No movements recorded"
                />
              }
            </Card>
          </div>
        )}
      </div>
    </div>
  )
}

// ── ACTIVITY LOG ──────────────────────────────────────────────

export default StockLedger
