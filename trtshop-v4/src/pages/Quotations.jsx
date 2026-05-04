import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { printInkjet } from '../lib/print'
import { logoB64, signB64, qrB64 } from '../assets/b64'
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

    const body = `<!DOCTYPE html>
  <html>
  <head>
    <meta charset="UTF-8">
    <title>TRT – Quotation ${esc(selected.quotation_number)}</title>
    <style>
      * { margin: 0; padding: 0; box-sizing: border-box; }
      @media print {
        @page { size: A4; margin: 0; }
        body { background: #fff !important; padding: 0 !important; }
        .page { box-shadow: none !important; max-width: none !important; min-height: auto !important; }
      }
      html, body { height: 100%; }
      body {
        font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif;
        color: #1a1a1a;
        background: #e9ecef;
        display: flex; justify-content: center;
        padding: 20px;
      }
      .page {
        background: #fff; width: 210mm; min-height: 297mm;
        padding: 18mm 16mm 14mm 16mm;
        box-shadow: 0 4px 28px rgba(0,0,0,.13);
        display: flex; flex-direction: column;
      }
    </style>
  </head>
  <body>
  <div class="page">

    <!-- HEADER -->
    <div style="display: flex; justify-content: space-between; align-items: flex-start; border-bottom: 3.5px solid #1e3a8a; padding-bottom: 20px; margin-bottom: 28px;">
      <div style="display: flex; align-items: center; gap: 16px;">
        <div style="width: 78px; height: 78px; display: flex; align-items: center; justify-content: center; border: 2px solid #d0d9ea; border-radius: 10px; padding: 5px; overflow: hidden;">
          <img src="${logoB64}" style="max-width: 100%; max-height: 100%; object-fit: contain;" alt="TRT" />
        </div>
        <div>
          <div style="font-size: 24px; font-weight: 900; color: #1e3a8a; margin-bottom: 6px; letter-spacing: 0.5px;">TRT GENERAL STORE</div>
          <div style="font-size: 11.5px; color: #444; line-height: 1.7; font-weight: 600;">
            (TRT HOTSPOT) 21/B1, VENKATESAPURAM,<br/>
            PERAMBALUR - 621212<br/>
            <span style="white-space: nowrap;">Ph: 9047191778 | Email: trtgeneralstoreperambalur@gmail.com</span><br/>
            <strong>GSTIN: 33ALNPJ1906G1ZC</strong>
          </div>
        </div>
      </div>
      <div style="text-align: right;">
        <div style="font-size: 32px; font-weight: 900; color: #1e3a8a; text-transform: uppercase; letter-spacing: 3px; line-height: 1;">Quotation</div>
      </div>
    </div>

    <!-- CLIENT & META -->
    <div style="display: flex; justify-content: space-between; margin-bottom: 24px; gap: 24px; align-items: flex-end;">
      <div style="flex: 1;">
        <div style="font-weight: 600; color: #999; text-transform: uppercase; font-size: 9px; letter-spacing: 0.8px; margin-bottom: 4px;">To,</div>
        <div style="font-size: 15px; font-weight: 700; margin-bottom: 2px; color: #111;">${esc(selected.customers?.name || 'Walk-in Customer')}</div>
        <div style="color: #666; font-weight: 500; font-size: 12px;">${selected.customers?.phone ? `Ph: ${esc(selected.customers.phone)} · ` : ''}PERAMBALUR</div>
      </div>
      <div style="display: flex; gap: 6px; flex-wrap: wrap; align-items: baseline;">
        <span style="font-size: 12px; color: #444; font-weight: 500; white-space: nowrap;"><b style="font-weight: 700; color: #1e3a8a;">Quotation No.</b> ${esc(selected.quotation_number)}</span>
        <span style="color: #ccc;">|</span>
        <span style="font-size: 12px; color: #444; font-weight: 500; white-space: nowrap;"><b style="font-weight: 700; color: #1e3a8a;">Date</b> ${esc(new Date(selected.created_at).toLocaleDateString('en-IN'))}</span>
      </div>
    </div>

    <!-- ITEMS TABLE (flex:1 pushes footer to bottom) -->
    <div style="flex: 1;">
      <div style="font-weight: 700; font-size: 10px; margin-bottom: 10px; color: #1e3a8a; text-transform: uppercase; letter-spacing: 0.8px; border-bottom: 1px solid #e2e8f0; padding-bottom: 6px;">Items Specification</div>

      <table style="width: 100%; border-collapse: collapse; margin-bottom: 24px; font-size: 12.5px; border: 1px solid #e2e8f0;">
        <thead>
          <tr style="background: #f1f5f9; color: #1e3a8a;">
            <th style="padding: 11px 12px; text-align: left; width: 50px; font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.4px; border-bottom: 2px solid #1e3a8a;">#</th>
            <th style="padding: 11px 12px; text-align: left; font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.4px; border-bottom: 2px solid #1e3a8a;">DESCRIPTION</th>
            <th style="padding: 11px 12px; text-align: center; width: 100px; font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.4px; border-bottom: 2px solid #1e3a8a;">QTY</th>
            <th style="padding: 11px 12px; text-align: right; width: 120px; font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.4px; border-bottom: 2px solid #1e3a8a;">PRICE</th>
            <th style="padding: 11px 12px; text-align: right; width: 140px; font-size: 10px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.4px; border-bottom: 2px solid #1e3a8a;">TOTAL</th>
          </tr>
        </thead>
        <tbody>
          ${items.map((i, idx) => `
            <tr style="border-bottom: 1px solid #eef1f6;${idx % 2 === 1 ? 'background:#fafbfd;' : ''}">
              <td style="padding: 12px; color: #999; font-weight: 500; font-size: 12px;">${idx + 1}</td>
              <td style="padding: 12px;">
                <div style="font-weight: 600; color: #1a1a1a; font-size: 13px;">${esc(i.products?.name || '')}</div>
                ${i.products?.brand ? `<div style="font-weight: 500; color: #888; font-size: 10.5px; margin-top: 2px;">Brand: ${esc(i.products.brand)}</div>` : ''}
              </td>
              <td style="padding: 12px; text-align: center; font-weight: 600; font-size: 12.5px;">${esc(i.qty)} ${esc(i.sale_unit)}</td>
              <td style="padding: 12px; text-align: right; color: #444; font-size: 12.5px;">₹${parseFloat(i.unit_price || 0).toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
              <td style="padding: 12px; text-align: right; font-weight: 700; color: #000; font-size: 12.5px;">₹${parseFloat(i.line_total || 0).toLocaleString('en-IN', { minimumFractionDigits: 2 })}</td>
            </tr>`).join('')}
        </tbody>
      </table>

      <!-- TOTALS -->
      <div style="display: flex; justify-content: flex-end; margin-bottom: 32px;">
        <div style="width: 300px; border: 1px solid #e2e8f0; border-radius: 8px; overflow: hidden;">
          <div style="display: flex; justify-content: space-between; padding: 10px 16px; font-size: 13px; font-weight: 600; color: #555; border-bottom: 1px solid #e8edf5;">
            <span>Sub Total</span>
            <span style="font-family: 'Courier New', monospace; font-weight: 700;">₹ ${total.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</span>
          </div>
          <div style="display: flex; justify-content: space-between; padding: 14px 16px; font-size: 16px; font-weight: 800; background: #1e3a8a; color: #fff;">
            <span>GRAND TOTAL</span>
            <span style="font-family: 'Courier New', monospace;">₹ ${total.toLocaleString('en-IN', { minimumFractionDigits: 2 })}</span>
          </div>
        </div>
      </div>
    </div>

    <!-- FOOTER (pushed to bottom by flex) -->
    <div style="display: flex; justify-content: space-between; align-items: flex-end; border-top: 3px solid #1e3a8a; padding-top: 24px; gap: 24px; margin-top: auto;">
      <div style="flex: 1;">
        <div style="margin-bottom: 18px; font-size: 13px; color: #444; line-height: 1.8; font-weight: 600;">
          <div>✅ Thank you for your enquiry.</div>
          <div>ℹ️ Quotation is valid only for 7 days.</div>
        </div>
        
        <div style="font-size: 12px; background: #f8fafc; padding: 18px 20px; border-radius: 12px; border: 1.5px solid #dde6f0;">
          <div style="display: flex; gap: 16px; align-items: flex-start;">
            <div style="flex: 1;">
              <div style="font-weight: 900; font-size: 11px; margin-bottom: 10px; color: #1e3a8a; border-bottom: 1.5px solid #dde6f0; padding-bottom: 7px; text-transform: uppercase; letter-spacing: 0.6px;">Payment Instructions</div>
              <div style="line-height: 2; color: #334155; font-weight: 600;">
                Account Number: <strong style="color: #000;">0800073000000013</strong><br/>
                IFSC Code: <strong style="color: #000;">SIBL0000800</strong><br/>
                Account Name: <strong style="color: #000;">T.R.T.GENERAL STORE</strong><br/>
                Bank: <strong style="color: #000;">South Indian Bank (PERAMBALUR)</strong>
              </div>
            </div>
            <div style="flex-shrink: 0; text-align: center;">
              <img src="${qrB64}" style="width: 110px; height: 110px;" alt="UPI QR" />
              <div style="font-size: 9px; color: #666; font-weight: 700; margin-top: 4px;">Scan to Pay (UPI)</div>
            </div>
          </div>
        </div>
      </div>

      <div style="text-align: right; width: 230px; flex-shrink: 0;">
        <div style="font-size: 14px; font-weight: 800; margin-bottom: 8px; color: #1e3a8a;">For, TRT GENERAL STORE</div>
        <div style="height: 65px; display: flex; align-items: flex-end; justify-content: flex-end; margin-bottom: 8px;">
          <img src="${signB64}" style="max-width: 150px; max-height: 65px; object-fit: contain;" alt="Signature" />
        </div>
        <div style="border-top: 2.5px solid #1e3a8a; padding-top: 10px; font-size: 10.5px; font-weight: 900; letter-spacing: 1.2px; color: #1e3a8a; text-transform: uppercase;">Authorized Signature</div>
      </div>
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
