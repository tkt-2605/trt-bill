import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { printInkjet } from '../lib/print'
import { logoB64, signB64 } from '../assets/b64'
import { Card, Table, Btn, fmt, PageHeader, Modal, Spinner } from '../components/UI'
import toast from 'react-hot-toast'
import { useNavigate } from 'react-router-dom'

function esc(v) {
  return String(v ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

export default function Quotations() {
  const [quotations, setQuotations]       = useState([])
  const [loading, setLoading]             = useState(true)
  const [selected, setSelected]           = useState(null)
  const [items, setItems]                 = useState([])
  const [itemsLoading, setItemsLoading]   = useState(false)
  const [deleting, setDeleting]           = useState(false)
  const [confirmDelete, setConfirmDelete] = useState(null)

  const navigate = useNavigate()

  useEffect(() => { loadQuotations() }, [])

  async function loadQuotations() {
    setLoading(true)
    const { data } = await supabase
      .from('quotations')
      .select('*, customers(name, phone), profiles!quotations_created_by_fkey(full_name)')
      .order('created_at', { ascending: false })
      .limit(300)
    setQuotations(data || [])
    setLoading(false)
  }

  async function openQuote(q) {
    setSelected(q)
    setItems([])
    setItemsLoading(true)
    const { data } = await supabase
      .from('quotation_items')
      .select('*, products(name,brand)')
      .eq('quotation_id', q.id)
    setItems(data || [])
    setItemsLoading(false)
  }

  async function softDelete(q) {
    setDeleting(true)
    try {
      await supabase.from('quotations').update({ status: 'cancelled' }).eq('id', q.id)
      toast.success(`Quotation ${q.quotation_number} cancelled`)
      setConfirmDelete(null); setSelected(null); loadQuotations()
    } catch (e) {
      toast.error(e.message || 'Failed to cancel')
    } finally {
      setDeleting(false)
    }
  }

  function handleConvertToBill() {
    // Navigate to /billing with quotation data
    const payload = {
      isQuotation: true,
      quotation_id: selected.id,
      customer_id: selected.customer_id,
      items: items.map(i => ({
        product_id: i.product_id,
        sale_unit: i.sale_unit,
        qty: parseFloat(i.qty),
      }))
    }
    // Convert to string and pass via localStorage or URL. Let's use localStorage for simplicity
    localStorage.setItem('shopos_draft_quote', JSON.stringify(payload))
    navigate('/billing')
  }

  async function printA4Quotation() {
    if (!selected) return
    const itemRows = items.map(i => `
      <tr>
        <td>${esc(i.products?.name || '')}</td>
        <td>${esc(i.products?.brand || '')}</td>
        <td style="text-align:center">${esc(i.qty)} ${esc(i.sale_unit)}</td>
        <td style="text-align:right">₹${parseFloat(i.unit_price||0).toLocaleString('en-IN',{minimumFractionDigits:2})}</td>
        <td style="text-align:right">₹${parseFloat(i.line_total||0).toLocaleString('en-IN',{minimumFractionDigits:2})}</td>
      </tr>`).join('')

    const subtotal = items.reduce((s,i) => s + parseFloat(i.line_total||0), 0)
    const discount = parseFloat(selected.discount_amount || 0)
    const total    = subtotal - discount

    const body = `
<html>
<head>
  <style>
    @media print {
      @page { margin: 0; }
      body { margin: 0; padding: 0; }
      .no-print { display: none !important; }
    }
    body { 
      font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; 
      color: #1a1a1a; 
      margin: 0;
      padding: 0.7in; /* Standard A4 padding */
    }
  </style>
</head>
<body>
  <!-- Header Section -->
  <div style="display: flex; justify-content: space-between; align-items: flex-start; border-bottom: 2px solid #1e3a8a; padding-bottom: 15px; margin-bottom: 25px;">
      <div style="display: flex; align-items: center; gap: 12px;">
        <!-- Embedded Base64 Image Logo -->
        <div style="width: 80px; height: 60px; display: flex; align-items: center; justify-content: center;">
          <img src="${logoB64}" style="max-width: 100%; max-height: 100%;" alt="TRT" />
        </div>
        <div>
          <div style="font-size: 22px; font-weight: 800; color: #1e3a8a; margin-bottom: 2px;">TRT GENERAL STORE</div>
          <div style="font-size: 11px; color: #444; line-height: 1.4; font-weight: 600;">
            (TRT HOTSPOT) 21/B1, VENKATESAPURAM,<br/>
            PERAMBALUR - 621212<br/>
            📞 9047191778 | 📧 trtgeneralstoreperambalur@gmail.com<br/>
            <strong>GSTIN: 33ALNPJ1906G1ZC</strong>
          </div>
        </div>
      </div>
      <div style="text-align: right;">
        <div style="font-size: 24px; font-weight: 900; color: #1e3a8a; margin-bottom: 5px; text-transform: uppercase; letter-spacing: 1px;">Quotation</div>
      </div>
    </div>

    <!-- Client & Meta Section -->
    <div style="display: flex; justify-content: space-between; margin-bottom: 30px; font-size: 13px;">
      <div>
        <div style="font-weight: 700; color: #666; text-transform: uppercase; font-size: 11px; margin-bottom: 4px;">To,</div>
        <div style="font-size: 16px; font-weight: 800; margin-bottom: 2px; color: #000;">${esc(selected.customers?.name || 'Walk-in Customer')}</div>
        ${selected.customers?.phone ? `<div style="color: #444; font-weight: 600;">Ph: ${esc(selected.customers.phone)}</div>` : ''}
        <div style="color: #666; width: 280px; font-weight: 500;">PERAMBALUR</div>
      </div>
      <div style="text-align: right; background: #f8fafc; padding: 12px; border-radius: 8px; border: 1px solid #e2e8f0;">
        <div style="margin-bottom: 6px; font-size: 14px;"><strong>Quotation#</strong> &nbsp; <span style="font-family: inherit; font-weight: 800; color: #1e3a8a;">${esc(selected.quotation_number)}</span></div>
        <div style="color: #444;"><strong>Date:</strong> &nbsp; ${esc(new Date(selected.created_at).toLocaleDateString('en-IN'))}</div>
      </div>
    </div>

    <div style="font-weight: 900; font-size: 11px; margin-bottom: 12px; color: #1e3a8a; text-transform: uppercase; letter-spacing: 0.5px;">Items Specification</div>

    <!-- Table Section -->
    <table style="width: 100%; border-collapse: collapse; margin-bottom: 20px; font-size: 12px; border: 1px solid #e2e8f0;">
      <thead>
        <tr style="background: #1e3a8a; color: #ffffff;">
          <th style="padding: 12px 10px; text-align: left; width: 40px;">#</th>
          <th style="padding: 12px 10px; text-align: left;">DESCRIPTION</th>
          <th style="padding: 12px 10px; text-align: center; width: 80px;">QTY</th>
          <th style="padding: 12px 10px; text-align: right; width: 100px;">PRICE</th>
          <th style="padding: 12px 10px; text-align: right; width: 120px;">TOTAL</th>
        </tr>
      </thead>
      <tbody>
        ${items.map((i, idx) => `
          <tr style="border-bottom: 1px solid #e2e8f0;">
            <td style="padding: 10px; color: #64748b;">${idx + 1}</td>
            <td style="padding: 10px;">
              <div style="font-weight: 800; color: #000; font-size: 13px;">${esc(i.products?.name || '')}</div>
              ${i.products?.brand ? `<div style="font-weight: 600; color: #64748b; font-size: 11px;">Brand: ${esc(i.products.brand)}</div>` : ''}
            </td>
            <td style="padding: 10px; text-align: center; font-weight: 700;">${esc(i.qty)} ${esc(i.sale_unit)}</td>
            <td style="padding: 10px; text-align: right; color: #444;">₹${parseFloat(i.unit_price || 0).toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
            <td style="padding: 10px; text-align: right; font-weight: 800; color: #000;">₹${parseFloat(i.line_total || 0).toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
          </tr>`).join('')}
      </tbody>
    </table>

    <!-- Totals Section -->
    <div style="display: flex; justify-content: flex-end; margin-bottom: 40px;">
      <div style="width: 300px;">
        <div style="display: flex; justify-content: space-between; font-size: 15px; font-weight: 900; padding: 12px; background: #f1f5f9; border-top: 3px solid #1e3a8a;">
          <span style="color: #1e3a8a;">GRAND TOTAL</span>
          <span style="color: #000;">₹${total.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</span>
        </div>
      </div>
    </div>

    <!-- Footer Section -->
    <div style="display: flex; justify-content: space-between; align-items: flex-end;">
      <div style="width: 320px;">
        <div style="margin-bottom: 20px; font-size: 12px; color: #444; line-height: 1.6; font-weight: 600;">
          <div>✅ Thank you for your enquiry.</div>
          <div>ℹ️ Quotation is valid only for 7 days.</div>
        </div>
        
        <div style="font-size: 11px; background: #f8fafc; padding: 15px; border-radius: 10px; border: 1px solid #e2e8f0;">
          <div style="font-weight: 800; font-size: 12px; margin-bottom: 8px; color: #1e3a8a; border-bottom: 1px solid #cbd5e1; padding-bottom: 4px;">Payment Instructions</div>
          <div style="margin-top: 5px; line-height: 1.7; color: #334155;">
            Account Number: <strong style="color: #000;">0800073000000013</strong><br/>
            IFSC Code: <strong style="color: #000;">SIBL0000800</strong><br/>
            Account Name: <strong style="color: #000;">T.R.T.GENERAL STORE</strong><br/>
            Bank: <strong style="color: #000;">South Indian Bank (PERAMBALUR)</strong>
          </div>
        </div>
      </div>

      <div style="text-align: right; width: 220px;">
        <div style="font-size: 14px; font-weight: 800; margin-bottom: 5px; color: #1e3a8a;">For, TRT GENERAL STORE</div>
        <img src="${signB64}" style="width: 120px; height: auto; margin-right: 20px; margin-bottom: 5px;" alt="Signature" />
        <div style="border-top: 2px solid #1e3a8a; padding-top: 8px; font-size: 11px; font-weight: 900; letter-spacing: 1px; color: #1e3a8a; text-transform: uppercase;">Authorized Signature</div>
      </div>
    </div>
  </body>
  </html>`

    await printInkjet(body)
  }

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Quotations" sub={`${quotations.length} records`} />

      <Card>
        <Table loading={loading}
          columns={[
            { key: 'quotation_number', label: 'Quote #', mono: true, nowrap: true },
            { key: 'date', label: 'Date', dim: true, render: r => new Date(r.created_at).toLocaleDateString('en-IN') },
            { key: 'customer', label: 'Customer', render: r => r.customers?.name || '—' },
            { key: 'total', label: 'Total', right: true, mono: true, bold: true, render: r => fmt(r.total_amount) },
            { key: 'status', label: 'Status', render: r => (
              <span style={{ 
                background: r.status === 'cancelled' ? 'var(--red-bg)' : 'var(--blue-bg)', 
                color: r.status === 'cancelled' ? 'var(--red)' : 'var(--blue)', 
                borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 
              }}>{r.status}</span>
            )}
          ]}
          rows={quotations}
          onRowClick={openQuote}
          emptyMsg="No quotations found"
        />
      </Card>

      <Modal open={!!selected} onClose={() => setSelected(null)} title={`Quotation ${selected?.quotation_number}`} width={580}>
        {selected && (
          <div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10, marginBottom: 20 }}>
              {[
                { l: 'Date',     v: new Date(selected.created_at).toLocaleDateString('en-IN') },
                { l: 'Customer', v: selected.customers?.name || '—' },
                { l: 'Operator', v: selected.profiles?.full_name || '—' },
                { l: 'Status',   v: selected.status },
              ].map(r => (
                <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                </div>
              ))}
            </div>

            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Items</div>
            {itemsLoading ? (
              <div style={{ padding: 20, display: 'flex', justifyContent: 'center' }}><Spinner size={24} /></div>
            ) : (
              items.map((item, i) => (
                <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '10px 0', borderBottom: '1px solid var(--border)', fontSize: 14 }}>
                  <div>
                    <div style={{ fontWeight: 700 }}>{item.products?.name}</div>
                    <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{item.qty} × {item.sale_unit} @ {fmt(item.unit_price)}</div>
                  </div>
                  <div style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(item.line_total)}</div>
                </div>
              ))
            )}

            <div style={{ marginTop: 16, background: 'var(--bg3)', borderRadius: 12, padding: '14px 16px', marginBottom: 20 }}>
              {selected.discount_amount > 0 && (
                <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 600, color: 'var(--text2)', marginBottom: 8 }}>
                  <span>Discount</span><span style={{ fontFamily: 'var(--mono)' }}>− {fmt(selected.discount_amount)}</span>
                </div>
              )}
              <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 20, fontWeight: 900 }}>
                <span>Total</span>
                <span style={{ fontFamily: 'var(--mono)', color: 'var(--blue)' }}>{fmt(selected.total_amount)}</span>
              </div>
            </div>

            <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
              <button 
                onClick={handleConvertToBill}
                style={{ background: 'var(--ink)', border: '2px solid var(--ink)', color: '#fff', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                🧾 Convert to Bill
              </button>
              
              <button 
                onClick={printA4Quotation}
                style={{ background: 'var(--bg2)', border: '2px solid var(--border)', color: 'var(--ink)', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                🖨 Print (A4)
              </button>
              
              {selected.status !== 'cancelled' && (
                <button 
                  onClick={() => setConfirmDelete(selected)}
                  style={{ background: 'var(--red-bg)', border: '2px solid var(--red)', color: 'var(--red)', borderRadius: 10, padding: '10px 18px', cursor: 'pointer', fontSize: 14, fontWeight: 800, fontFamily: 'var(--font)' }}>
                  🗑 Cancel Quote
                </button>
              )}
            </div>
          </div>
        )}
      </Modal>

      <Modal open={!!confirmDelete} onClose={() => setConfirmDelete(null)} title="Cancel Quotation?" width={420}>
        {confirmDelete && (
          <div>
            <div style={{ background: 'var(--red-bg)', border: '2px solid var(--red)', borderRadius: 12, padding: '16px 18px', marginBottom: 20 }}>
              <div style={{ fontWeight: 800, fontSize: 15, color: 'var(--red)', marginBottom: 6 }}>Cancel this quotation?</div>
              <div style={{ fontSize: 13, fontWeight: 600, color: 'var(--text2)', lineHeight: 1.6 }}>
                Quote <strong>{confirmDelete.quotation_number}</strong> — {fmt(confirmDelete.total_amount)}<br/>
                This action will mark the quotation as cancelled.
              </div>
            </div>
            <div style={{ display: 'flex', gap: 10, justifyContent: 'flex-end' }}>
              <Btn onClick={() => setConfirmDelete(null)} variant="ghost">Keep</Btn>
              <Btn onClick={() => softDelete(confirmDelete)} variant="danger" loading={deleting}>
                {deleting ? '' : 'Yes, Cancel'}
              </Btn>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}
