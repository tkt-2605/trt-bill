// ReturnsHistory — Return tracking
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Modal, Badge, fmt, PageHeader, Table } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'

function ReturnsHistory() {
  const { user } = useAuth()
  const [rows, setRows] = useState([])
  const [loading, setLoading] = useState(true)
  const [search, setSearch] = useState('')
  const [dateFrom, setDateFrom] = useState('')
  const [dateTo, setDateTo] = useState('')
  const [detModal, setDetModal] = useState(null) // Stores { id, items: [...] }
  const [previewBill, setPreviewBill] = useState(null)

  useEffect(() => { load() }, [dateFrom, dateTo])

  async function load() {
    setLoading(true)
    try {
      let q = supabase.from('bill_returns')
        .select(`
          id, bill_id, return_date, total_refund, notes, created_at,
          bills(bill_number, customer_id, customers(name))
        `)
        .order('created_at', { ascending: false })

      if (dateFrom) q = q.gte('return_date', dateFrom)
      if (dateTo)   q = q.lte('return_date', dateTo)

      const { data, error } = await q
      if (error) throw error
      setRows(data || [])
    } catch (e) {
      toast.error(e.message || 'Failed to load returns')
    } finally {
      setLoading(false)
    }
  }

  async function openDetail(ret) {
    try {
      const { data, error } = await supabase.from('bill_return_items')
        .select('*, products(name, brand, hsn_code)')
        .eq('return_id', ret.id)
      if (error) throw error
      setDetModal({ ...ret, items: data || [] })
    } catch (e) {
      toast.error('Failed to load return items')
    }
  }

  // Sum the per-line CGST/SGST that was reversed on this return
  function reversedTax(items = []) {
    return items.reduce(
      (acc, r) => ({
        cgst: acc.cgst + parseFloat(r.cgst_amount || 0),
        sgst: acc.sgst + parseFloat(r.sgst_amount || 0),
      }),
      { cgst: 0, sgst: 0 }
    )
  }

  const filtered = rows.filter(r => {
    const s = search.toLowerCase()
    const bNum = r.bills?.bill_number?.toLowerCase() || ''
    const cName = r.bills?.customers?.name?.toLowerCase() || ''
    return !s || bNum.includes(s) || cName.includes(s)
  })

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader
        title="Returns History"
        sub="Track item returns, quantities, and refunds"
      />

      <div style={{ display: 'flex', gap: 12, marginBottom: 24, flexWrap: 'wrap' }}>
        <div style={{ flex: 1, minWidth: 200 }}>
          <Input placeholder="Search Bill # or Customer..." value={search} onChange={e => setSearch(e.target.value)} />
        </div>
        <div style={{ width: 140 }}>
          <Input type="date" label="From" value={dateFrom} onChange={e => setDateFrom(e.target.value)} />
        </div>
        <div style={{ width: 140 }}>
          <Input type="date" label="To" value={dateTo} onChange={e => setDateTo(e.target.value)} />
        </div>
      </div>

      <Card>
        <Table
          loading={loading}
          columns={[
            { key: 'date', label: 'Return Date', render: r => new Date(r.created_at).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' }) },
            { key: 'bill', label: 'Original Bill', bold: true, render: r => r.bills?.bill_number || '—' },
            { key: 'customer', label: 'Customer', render: r => r.bills?.customers?.name || 'Walk-in' },
            { key: 'refund', label: 'Total Refund', right: true, render: r => <span style={{ fontWeight: 800, color: 'var(--red)' }}>{fmt(r.total_refund)}</span> },
            { key: 'notes', label: 'Notes', dim: true, render: r => r.notes || '—' },
            {
              key: 'actions', label: '', right: true, render: r => (
                <Btn size="sm" variant="ghost" onClick={() => openDetail(r)}>👁 View Items</Btn>
              )
            }
          ]}
          rows={filtered}
          emptyMsg="No return records found"
        />
      </Card>

      {/* Return Detail Modal */}
      <Modal open={!!detModal} onClose={() => setDetModal(null)} title={`Return Detail — Bill ${detModal?.bills?.bill_number}`} width={500}>
        {detModal && (() => {
          const tt = reversedTax(detModal.items)
          return (
          <div>
            <div style={{ marginBottom: 20, padding: 12, border: '2px solid var(--border)', borderRadius: 12, background: 'var(--bg3)' }}>
               <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 4 }}>Return Information</div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 700 }}>
                  <span>Refunded Amount</span>
                  <span style={{ color: 'var(--red)', fontWeight: 900 }}>{fmt(detModal.total_refund)}</span>
               </div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, color: 'var(--text2)', marginTop: 6 }}>
                  <span>CGST Reversed</span>
                  <span style={{ fontFamily: 'var(--mono)', color: 'var(--blue)', fontWeight: 800 }}>− {fmt(tt.cgst)}</span>
               </div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, color: 'var(--text2)', marginTop: 2 }}>
                  <span>SGST Reversed</span>
                  <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)', fontWeight: 800 }}>− {fmt(tt.sgst)}</span>
               </div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, color: 'var(--text2)', marginTop: 4, paddingTop: 4, borderTop: '1px dashed var(--border)' }}>
                  <span>Return Date</span>
                  <span>{new Date(detModal.created_at).toLocaleString()}</span>
               </div>
            </div>

            <Table
              columns={[
                { key: 'name', label: 'Product', render: r => (
                  <div>
                    <div style={{ fontWeight: 700 }}>{r.products?.name}</div>
                    <div style={{ fontSize: 10, color: 'var(--text3)' }}>
                      {r.products?.brand}{r.products?.hsn_code ? ` · HSN ${r.products.hsn_code}` : ''}
                    </div>
                  </div>
                )},
                { key: 'qty', label: 'Qty Ret.', right: true, render: r => <span style={{ fontWeight: 800 }}>{r.qty_returned}</span> },
                { key: 'cgst', label: 'CGST', right: true, render: r => <span style={{ fontFamily: 'var(--mono)', color: 'var(--blue)', fontWeight: 700 }}>{fmt(r.cgst_amount)}</span> },
                { key: 'sgst', label: 'SGST', right: true, render: r => <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)', fontWeight: 700 }}>{fmt(r.sgst_amount)}</span> },
                { key: 'amount', label: 'Refund', right: true, render: r => <span style={{ fontWeight: 700 }}>{fmt(r.refund_amount)}</span> }
              ]}
              rows={detModal.items}
            />
            
            <div style={{ marginTop: 20, display: 'flex', justifyContent: 'flex-end' }}>
              <Btn onClick={() => setDetModal(null)}>Close</Btn>
            </div>
          </div>
          )
        })()}
      </Modal>
    </div>
  )
}

export default ReturnsHistory
