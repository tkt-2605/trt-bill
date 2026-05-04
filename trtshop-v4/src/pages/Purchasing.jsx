// Purchasing — Purchase Orders
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Select, Modal, Badge, fmt, PageHeader, Table, Spinner } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'
import ActionBar from '../components/ActionBar'
import { logActivity, logCashMovement } from '../lib/activity'
import { printInkjet } from '../lib/print'

const UNITS = ['piece', 'box', 'sheet', 'metre', 'kg', 'litre', 'dozen', 'ream', 'packet', 'roll'].map(u => ({ value: u, label: u }))

function PoItemEditor({ items, setItems, allProducts, prodOpts, onAddBlank }) {
  return (
    <>
      {items.map((item, i) => {
        const prod = allProducts.find(p => String(p.id) === String(item.product_id))
        const unitOpts = prod ? [
          { value: prod.base_unit, label: prod.base_unit },
          ...(prod.unit_conversions || []).map(u => ({ value: u.sale_unit, label: `${u.sale_unit} (${u.base_unit_qty} ${prod.base_unit}s)` })),
        ] : [{ value: 'piece', label: 'piece' }]

        const conv = prod?.unit_conversions?.find(u => u.sale_unit === item.sale_unit)
        const bpq = conv?.base_unit_qty || 1
        const lineTotal = (parseFloat(item.qty) || 0) * (parseFloat(item.unit_cost) || 0)

        return (
          <div key={i} style={{ background: 'var(--bg3)', borderRadius: 12, padding: '12px 14px', marginBottom: 12, border: '1.5px solid var(--border)' }}>
            <div style={{ display: 'flex', gap: 10, alignItems: 'center', marginBottom: 10 }}>
              <div style={{ flex: 1 }}>
                {prod ? (
                  <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                    <div style={{ fontWeight: 800, fontSize: 15, color: 'var(--ink)' }}>{prod.name} <span style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 12 }}>{prod.brand}</span></div>
                    <button onClick={() => setItems(p => p.map((x, idx) => idx === i ? { ...x, product_id: '' } : x))}
                      style={{ background: 'none', border: 'none', color: 'var(--accent)', fontSize: 11, fontWeight: 700, cursor: 'pointer' }}>Change Product</button>
                  </div>
                ) : (
                  <div style={{ position: 'relative' }}>
                    <div style={{ display: 'flex', gap: 8 }}>
                      <input
                        placeholder="Search product..."
                        list={`prodlist-${i}`}
                        value={item._searchInput ?? (allProducts.find(p => String(p.id) === String(item.product_id))?.name || '')}
                        onChange={e => {
                          const val = e.target.value
                          const found = allProducts.find(p => p.name === val || (p.brand ? `${p.name} (${p.brand})` : p.name) === val)
                          if (found) {
                            setItems(p => p.map((x, idx) => idx === i ? {
                              ...x,
                              product_id: String(found.id),
                              sale_unit: found.base_unit || x.sale_unit || 'piece',
                              unit_cost: found.cost_price || 0,
                              _searchInput: undefined
                            } : x))
                          } else {
                            setItems(p => p.map((x, idx) => idx === i ? { ...x, _searchInput: val, product_id: '' } : x))
                          }
                        }}
                        style={{
                          flex: 1,
                          padding: '10px 14px',
                          background: 'var(--bg)',
                          border: '2px solid var(--border)',
                          borderRadius: 10,
                          fontSize: 14,
                          fontWeight: 700,
                          fontFamily: 'var(--font)',
                          outline: 'none',
                        }}
                        onFocus={e => e.target.style.borderColor = 'var(--accent)'}
                        onBlur={e => e.target.style.borderColor = 'var(--border)'}
                      />
                      <datalist id={`prodlist-${i}`}>
                        {allProducts.map(p => <option key={p.id} value={p.brand ? `${p.name} (${p.brand})` : p.name} />)}
                      </datalist>
                      {/* Only show 'Add' button if Purchasing component provides setAddProductModal */}
                      <button onClick={() => {
                        setItems(p => p.map((x, idx) => idx === i ? { ...x, product_id: 'NEW' } : x))
                        document.dispatchEvent(new CustomEvent('OPEN_ADD_PRODUCT'))
                      }} style={{ background: 'var(--green-bg)', border: 'none', borderRadius: 10, padding: '0 12px', cursor: 'pointer', color: 'var(--green)', fontSize: 12, fontWeight: 700 }}>+ Add</button>
                    </div>
                  </div>
                )}
              </div>
              {items.length > 1 && (
                <button onClick={() => setItems(p => p.filter((_, idx) => idx !== i))}
                  style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 8, width: 32, height: 32, cursor: 'pointer', color: 'var(--red)', fontSize: 16, display: 'flex', alignItems: 'center', justifyContent: 'center' }}>✕</button>
              )}
            </div>

            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr 1fr', gap: 10, alignItems: 'flex-end' }}>
              <Select label="Unit" value={item.sale_unit}
                onChange={e => setItems(p => p.map((x, idx) => idx === i ? { ...x, sale_unit: e.target.value } : x))}
                options={unitOpts} />
              <Input label="Qty" type="number" min={1} value={item.qty}
                onChange={e => setItems(p => p.map((x, idx) => idx === i ? { ...x, qty: e.target.value } : x))} />
              <Input label="Cost ₹" type="number" min={0} step={0.5} value={item.unit_cost}
                onChange={e => setItems(p => p.map((x, idx) => idx === i ? { ...x, unit_cost: e.target.value } : x))} />
              <div style={{ textAlign: 'right' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>Total</div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 16, color: 'var(--accent)' }}>{fmt(lineTotal)}</div>
              </div>
            </div>
            {bpq > 1 && (
              <div style={{ marginTop: 6, fontSize: 11, color: 'var(--blue)', fontWeight: 600 }}>
                📦 {item.qty} {item.sale_unit} = {parseFloat(item.qty) * bpq} {prod?.base_unit}s and will update cost price to {fmt(parseFloat(item.unit_cost) / bpq)}/{prod?.base_unit}
              </div>
            )}
          </div>
        )
      })}
      <Btn onClick={onAddBlank} variant="ghost" size="sm" style={{ width: '100%', borderStyle: 'dashed', marginBottom: 20 }}>+ Add Item to PO</Btn>
    </>
  )
}

function Purchasing() {
  const { user } = useAuth()
  const [pos, setPOs] = useState([])
  const [suppliers, setSuppliers] = useState([])
  const [products, setProducts] = useState([])
  const [loading, setLoading] = useState(true)
  const [createModal, setCreateModal] = useState(false)
  const [editModal, setEditModal] = useState(null)
  const [editItems, setEditItems] = useState([])
  const [selected, setSelected] = useState(null)
  const [poItems, setPoItems] = useState([])
  const [suppId, setSuppId] = useState('')
  const [saving, setSaving] = useState(false)
  const [receiving, setReceiving] = useState(false)
  const [cancelling, setCancelling] = useState(false)
  const [deleting, setDeleting] = useState(false)
  const [receiveModal, setReceiveModal] = useState(null)   // PO being received
  const [payType, setPayType] = useState('paid') // 'paid' | 'owed' | 'split'
  const [paidNow, setPaidNow] = useState('')     // amount paid now for split
  const [payMethod, setPayMethod] = useState('cash')
  const [refNum, setRefNum] = useState('')
  const [addSupplierModal, setAddSupplierModal] = useState(false)
  const [suppForm, setSuppForm] = useState({ name: '', contact_person: '', phone: '' })
  const [suppSaving, setSuppSaving] = useState(false)
  const [addProductModal, setAddProductModal] = useState(false)
  const [prodForm, setProdForm] = useState({ name: '', brand: '', base_unit: 'piece', base_price: '', cost_price: '' })
  const [prodSaving, setProdSaving] = useState(false)
  const [allProducts, setAllProducts] = useState([])

  useEffect(() => { load() }, [])
  useEffect(() => {
    const handler = () => setAddProductModal(true)
    document.addEventListener('OPEN_ADD_PRODUCT', handler)
    return () => document.removeEventListener('OPEN_ADD_PRODUCT', handler)
  }, [])

  // When supplier changes, filter products to those linked via supplier_products
  // Always falls back to ALL products if no mappings exist (which is the common case)
  useEffect(() => {
    if (!suppId || !allProducts.length) return  // wait until products are loaded
    supabase.from('supplier_products')
      .select('product_id')
      .eq('supplier_id', parseInt(suppId))
      .then(({ data }) => {
        if (!data?.length) {
          setProducts(allProducts)  // no mappings — show all
        } else {
          const ids = new Set(data.map(r => r.product_id))
          const filtered = allProducts.filter(p => ids.has(p.id))
          setProducts(filtered.length ? filtered : allProducts)  // safety fallback
        }
      })
  }, [suppId, allProducts])

  async function load() {
    setLoading(true)
    const [p, s, pr] = await Promise.all([
      supabase.from('purchase_orders').select('*, suppliers(name), purchase_order_items(*, products(name,base_unit,unit_conversions(sale_unit,base_unit_qty)))').order('created_at', { ascending: false }),
      supabase.from('suppliers').select('*').eq('is_active', true),
      supabase.from('products').select('id,name,brand,base_unit,cost_price,unit_conversions(sale_unit,base_unit_qty)').eq('is_active', true).order('name'),
    ])
    setPOs(p.data || [])
    setSuppliers(s.data || [])
    setAllProducts(pr.data || [])
    setProducts(pr.data || [])
    // Removed default auto-select for supplier to ensure explicit selection
    setLoading(false)
  }

  // Lightweight refresh — just reload POs without touching supplier/product dropdowns
  async function refreshPOs() {
    const { data } = await supabase
      .from('purchase_orders')
      .select('*, suppliers(name), purchase_order_items(*, products(name,base_unit,unit_conversions(sale_unit,base_unit_qty)))')
      .order('created_at', { ascending: false })
    if (data) setPOs(data)
  }

  async function addSupplier() {
    if (!suppForm.name) { toast.error('Supplier name required'); return }
    setSuppSaving(true)
    const { data, error } = await supabase.from('suppliers').insert({ name: suppForm.name, contact_person: suppForm.contact_person || null, phone: suppForm.phone || null }).select().single()
    if (error) { toast.error(error.message); setSuppSaving(false); return }
    toast.success('Supplier added!')
    setAddSupplierModal(false); setSuppForm({ name: '', contact_person: '', phone: '' }); setSuppSaving(false)
    load(); setSuppId(data.id)
  }

  async function addProduct() {
    if (!prodForm.name || !prodForm.base_price) { toast.error('Name and Sell Price required'); return }
    setProdSaving(true)
    const { data, error } = await supabase.from('products').insert({
      name: prodForm.name, brand: prodForm.brand || null,
      base_unit: prodForm.base_unit, base_price: parseFloat(prodForm.base_price),
      cost_price: parseFloat(prodForm.cost_price) || 0,
      updated_by: user?.id || null
    }).select().single()
    if (error) { toast.error(error.message); setProdSaving(false); return }

    // Auto-link to current supplier
    if (suppId) {
      await supabase.from('supplier_products').upsert({
        supplier_id: parseInt(suppId), product_id: data.id,
        cost_price: parseFloat(prodForm.cost_price) || null, updated_by: user?.id || null
      }, { onConflict: 'supplier_id,product_id' })
    }

    toast.success('Product added and linked!')
    setAddProductModal(false); setProdForm({ name: '', brand: '', base_unit: 'piece', base_price: '', cost_price: '' })
    await load()
    // Find the item that was being edited (if any) and update its product_id
    setPoItems(prev => prev.map(it => it.product_id === 'NEW' ? { ...it, product_id: String(data.id), sale_unit: data.base_unit, unit_cost: data.cost_price || 0 } : it))
    setProdSaving(false)
  }

  async function createPO() {
    if (!suppId || !poItems.length) { toast.error('Select supplier and add items'); return }
    // Validate all items have valid products
    for (const item of poItems) {
      const pid = parseInt(item.product_id)
      if (!pid || isNaN(pid)) { toast.error('Please select a valid product for all items'); return }
      if (!parseFloat(item.qty) || parseFloat(item.qty) <= 0) { toast.error('Quantity must be greater than 0'); return }
    }
    setSaving(true)
    const yr = new Date().getFullYear().toString().slice(-2)
    const { data: pn } = await supabase.rpc('next_bill_number', { p_year: `PO${yr}` })
    const total = poItems.reduce((s, i) => s + parseFloat(i.qty || 0) * parseFloat(i.unit_cost || 0), 0)
    const { data: po, error } = await supabase.from('purchase_orders').insert({
      po_number: pn || `PO-${Date.now()}`, supplier_id: parseInt(suppId),
      status: 'ordered', order_date: new Date().toISOString().split('T')[0], total_amount: total,
    }).select().single()
    if (error) { toast.error(error.message); setSaving(false); return }
    const { error: itemsErr } = await supabase.from('purchase_order_items').insert(poItems.map(i => ({
      po_id: po.id,
      product_id: parseInt(i.product_id),
      sale_unit: i.sale_unit || 'piece',
      qty_ordered: parseFloat(i.qty),
      qty_received: 0,
      unit_cost: parseFloat(i.unit_cost) || 0,
      line_total: parseFloat(i.qty) * (parseFloat(i.unit_cost) || 0),
    })))
    if (itemsErr) { toast.error(itemsErr.message); setSaving(false); return }
    await logActivity(user?.id, 'CREATE_PO', 'purchase_order', po.id, {
      po_number: po.po_number,
      supplier_id: parseInt(suppId),
      item_count: poItems.length,
      total_amount: total,
    })
    toast.success('Purchase order created!')
    setCreateModal(false); setPoItems([]); load(); setSaving(false)
  }

  // Edit PO (allowed on any status — re-opens with current items)
  function openEdit(po) {
    setEditModal(po)
    setEditItems(po.purchase_order_items.map(i => ({
      id: i.id, product_id: String(i.product_id), sale_unit: i.sale_unit,
      qty: i.qty_ordered, unit_cost: i.unit_cost,
    })))
  }

  async function saveEdit() {
    if (!editItems.length) { toast.error('Add at least one item'); return }
    setSaving(true)
    try {
      await supabase.from('purchase_order_items').delete().eq('po_id', editModal.id)
      const total = editItems.reduce((s, i) => s + parseFloat(i.qty || 0) * parseFloat(i.unit_cost || 0), 0)
      await supabase.from('purchase_order_items').insert(editItems.map(i => ({
        po_id: editModal.id, product_id: parseInt(i.product_id), sale_unit: i.sale_unit || 'piece',
        qty_ordered: parseFloat(i.qty), qty_received: 0, unit_cost: parseFloat(i.unit_cost),
        line_total: parseFloat(i.qty) * parseFloat(i.unit_cost),
      })))
      await supabase.from('purchase_orders').update({ total_amount: total }).eq('id', editModal.id)
      await logActivity(user?.id, 'EDIT_PO', 'purchase_order', editModal.id, {
        po_number: editModal.po_number,
        item_count: editItems.length,
        total_amount: total,
        status: editModal.status,
      })
      toast.success('PO updated!')
      setEditModal(null); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  // Delete PO (any status except received — received affects stock)
  async function deletePO(po) {
    if (po.status === 'received') { toast.error("Can't delete a received PO — it has updated stock"); return }
    if (!window.confirm(`Delete ${po.po_number}? This cannot be undone.`)) return
    setDeleting(po.id)
    await supabase.from('purchase_order_items').delete().eq('po_id', po.id)
    await supabase.from('purchase_orders').delete().eq('id', po.id)
    await logActivity(user?.id, 'DELETE_PO', 'purchase_order', po.id, {
      po_number: po.po_number,
      previous_status: po.status,
    })
    toast.success(`${po.po_number} deleted`)
    setSelected(null); setDeleting(false); load()
  }

  // Cancel PO
  async function cancelPO(po) {
    if (po.status === 'received') { toast.error('Use Reverse for received POs'); return }
    setCancelling(po.id)
    await supabase.from('purchase_orders').update({ status: 'cancelled' }).eq('id', po.id)
    await logActivity(user?.id, 'CANCEL_PO', 'purchase_order', po.id, {
      po_number: po.po_number,
      previous_status: po.status,
      new_status: 'cancelled',
    })
    toast.success(`PO ${po.po_number} cancelled`)
    setCancelling(false); load()
  }

  // Reverse a received PO — subtracts stock back and marks cancelled
  async function reversePO(po) {
    if (!window.confirm(`Reverse ${po.po_number}?\n\nThis will:\n• Remove the stock that was added\n• Reverse any supplier balance owed\n• Mark PO as cancelled\n\nNote: cost price will not be auto-reverted — update it manually in Inventory if needed.`)) return
    setReceiving(po.id)
    try {
      const { data: result, error } = await supabase.rpc('reverse_purchase_order', {
        p_po_id:       po.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error
      toast.success(`PO ${po.po_number} reversed — stock removed`)
      setSelected(null); refreshPOs()
    } catch (e) { toast.error(e.message) }
    finally { setReceiving(false) }
  }

  // Open receive modal — choose payment type before confirming
  function openReceive(po) {
    if (po.status !== 'ordered') {
      toast.error(`Cannot receive a PO with status: ${po.status}`)
      return
    }
    setReceiveModal(po)
    setPayType('paid')
    setPaidNow('')
    setPayMethod('cash')
    setRefNum('')
  }

  // Confirm receive with payment type
  async function confirmReceive() {
    const po = receiveModal

    if (po.status === 'received') {
      toast.error('This PO is already received')
      setReceiveModal(null)
      return
    }

    setReceiveModal(null)
    setReceiving(po.id)
    // Optimistic UI update
    setPOs(prev => prev.map(p =>
      p.id === po.id
        ? { ...p, status: 'received', received_date: new Date().toISOString().split('T')[0] }
        : p
    ))

    try {
      // Build items array for the RPC
      const items = po.purchase_order_items.map(item => {
        const prod = allProducts.find(p => String(p.id) === String(item.product_id))
        const conv = prod?.unit_conversions?.find(u => u.sale_unit === item.sale_unit)
        const bpq  = conv?.base_unit_qty && parseFloat(conv.base_unit_qty) > 0
          ? parseFloat(conv.base_unit_qty) : 1
        return {
          product_id:    parseInt(item.product_id),
          qty_ordered:   parseFloat(item.qty_ordered),
          base_unit_qty: bpq,
          unit_cost:     parseFloat(item.unit_cost || 0),
        }
      })

      const paidNowNum = Math.min(parseFloat(paidNow) || 0, parseFloat(po.total_amount))

      const { data: result, error } = await supabase.rpc('receive_purchase_order', {
        p_data: {
          po_id:        po.id,
          pay_type:     payType,
          pay_method:   payType === 'owed' ? null : payMethod,
          paid_now:     payType === 'split' ? paidNowNum : null,
          reference:    payType === 'owed' ? null : refNum || null,
          operator_id:  user?.id || null,
          items,
        },
      })
      if (error) throw error

      // Cash counter log for the paid portion — best-effort.
      const paid = result.paid
      if (payMethod === 'cash' && paid > 0) {
        try {
          await logCashMovement({
            amount:        parseFloat(paid.toFixed(2)),
            direction:     'out',
            sourceType:    'purchase_receive_payment',
            sourceId:      po.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              po_number:   po.po_number,
              supplier_id: po.supplier_id,
              paid,
              owed:        result.owed,
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`PO ${po.po_number} received`)
      setReceiving(null); refreshPOs()
    } catch (e) {
      toast.error(e.message || 'Receive failed')
      refreshPOs()       // roll back optimistic update on error
      setReceiving(null)
    }
  }

  async function printPurchaseA4(po) {
    if (!po) return

    const esc = (v) => String(v ?? '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#39;')

    const rows = (po.purchase_order_items || []).map((item, idx) => `
      <tr>
        <td>${idx + 1}</td>
        <td>${esc(item.products?.name || '')} ${esc(item.sale_unit)}</td>
        <td class="right">${esc(item.qty_ordered)}</td>
        <td class="right">₹${esc(fmt(item.unit_cost))}</td>
        <td class="right">₹${esc(fmt(item.line_total))}</td>
      </tr>
    `).join('')

    const html = `
<style>
*{margin:0;padding:0;box-sizing:border-box;}
body{
  font-family:'Segoe UI',Tahoma,Geneva,Verdana,sans-serif;
  color:#1a1a1a;
  background:#fff;
}
.page{
  background:#fff;
  max-width:760px;
  margin:0 auto;
  padding:0;
}
.header{
  display:flex;
  justify-content:space-between;
  align-items:flex-end;
  border-bottom:2px solid #1a1a1a;
  padding-bottom:12px;
  margin-bottom:24px;
}
.title{font-size:26px;font-weight:800;letter-spacing:-0.5px;}
.sub-title{font-size:14px;color:#555;}
.meta-box{
  display:grid;
  grid-template-columns:1fr 1fr;
  gap:24px;
  margin-bottom:24px;
  font-size:13px;
}
.meta-box strong{font-weight:700;}
.table{width:100%;border-collapse:collapse;margin-bottom:24px;font-size:13px;}
.table th{text-align:left;border-bottom:1px solid #1a1a1a;padding:8px 4px;font-weight:700;}
.table td{border-bottom:1px solid #dee2e6;padding:8px 4px;}
.table th.right,.table td.right{text-align:right;}
.table th.center,.table td.center{text-align:center;}
.totals{width:280px;float:right;font-size:14px;}
.totals .row{display:flex;justify-content:space-between;padding:4px 0;}
.totals .row.grand{border-top:2px solid #1a1a1a;font-weight:800;font-size:18px;margin-top:6px;padding-top:8px;}
.footer{clear:both;text-align:center;font-size:12px;color:#888;margin-top:48px;border-top:1px solid #dee2e6;padding-top:16px;}
</style>
<div class="page">
  <div class="header">
    <div>
      <div class="title">PURCHASE ORDER</div>
      <div class="sub-title">TRT General Store</div>
    </div>
    <div style="text-align:right;">
      <div style="font-weight:700;font-size:18px;">PO #: ${esc(po.po_number)}</div>
      <div style="font-size:13px;color:#555;margin-top:4px;">Date: ${esc(po.order_date || '-')}</div>
    </div>
  </div>

  <div class="meta-box">
    <div>
      <div style="font-weight:800;margin-bottom:4px;">To (Supplier):</div>
      <div style="font-size:15px;font-weight:600;">${esc(po.suppliers?.name || 'Walk-in')}</div>
      <div>${esc(po.suppliers?.contact_info || '')}</div>
      <div>GSTIN: ${esc(po.suppliers?.gstin || 'N/A')}</div>
    </div>
    <div>
      <div style="font-weight:800;margin-bottom:4px;">Delivery Location:</div>
      <div style="font-weight:600;">TRT General Store</div>
      <div>Main Warehouse</div>
      <div>Contact: +91 xxxxxxxxxx</div>
    </div>
  </div>

  <table class="table">
    <thead>
      <tr>
        <th width="5%">#</th>
        <th width="45%">Item Description</th>
        <th width="15%" class="right">Qty</th>
        <th width="15%" class="right">Rate</th>
        <th width="20%" class="right">Total</th>
      </tr>
    </thead>
    <tbody id="po-items">
      ${rows}
    </tbody>
  </table>

  <div class="totals">
    <div class="row">
      <span>Subtotal</span>
      <span>₹${esc(fmt(po.total_amount || 0))}</span>
    </div>
    <div class="row grand">
      <span>Total Amount</span>
      <span>₹${esc(fmt(po.total_amount || 0))}</span>
    </div>
  </div>

  <div style="clear:both; padding-top:48px;">
    <div style="font-weight:600;margin-bottom:8px;">Terms & Conditions:</div>
    <ul style="font-size:12px;color:#444;padding-left:20px;line-height:1.6;">
      <li>Please reference the PO number on all invoices and shipping documents.</li>
      <li>All items must meet agreed quality standards. Damaged goods will be rejected.</li>
      <li>Delivery expected within agreed timeframe.</li>
    </ul>
  </div>

  <div style="margin-top:60px; display:flex; justify-content:space-between; width:100%;">
    <div style="text-align:center; width:200px;">
      <div style="border-bottom:1px solid #1a1a1a; margin-bottom:8px; height:40px;"></div>
      <div style="font-size:12px; font-weight:600;">Authorized Signatory</div>
      <div style="font-size:11px; color:#555;">TRT General Store</div>
    </div>
    <div style="text-align:center; width:200px;">
      <div style="border-bottom:1px solid #1a1a1a; margin-bottom:8px; height:40px;"></div>
      <div style="font-size:12px; font-weight:600;">Supplier Acceptance</div>
      <div style="font-size:11px; color:#555;">Sign & Stamp</div>
    </div>
  </div>

  <div class="footer">
    Generated by TRT ShopOS &bull; ${esc(new Date().toLocaleString())}
  </div>
</div>`

    await printInkjet(html)
  }

  const suppOpts = suppliers.map(s => ({ value: String(s.id), label: s.name }))
  const prodOpts = products.map(p => ({ value: String(p.id), label: `${p.name}${p.brand ? ` (${p.brand})` : ''}` }))

  // PoItemEditor is defined at module level below to avoid remount issues

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Purchasing" sub="Purchase orders"
        actions={
          <div style={{ display: 'flex', gap: 10 }}>
            <Btn onClick={() => setAddSupplierModal(true)} variant="ghost">+ Supplier</Btn>
            <Btn onClick={() => {
              if (!products.length) { toast.error('Products not loaded yet, please wait'); return }
              setSuppId('')
              setPoItems([])
              setCreateModal(true)
            }} variant="primary">+ New PO</Btn>
          </div>
        }
      />
      <Card>
        <Table loading={loading}
          columns={[
            { key: 'po_number', label: 'PO Number', mono: true, nowrap: true },
            { key: 'supplier', label: 'Supplier', render: r => r.suppliers?.name },
            { key: 'order_date', label: 'Date', dim: true },
            { key: 'items', label: 'Items', render: r => `${r.purchase_order_items?.length} items`, dim: true },
            { key: 'total', label: 'Value', right: true, mono: true, bold: true, render: r => fmt(r.total_amount) },
            {
              key: 'status', label: 'Status', render: r => {
                const colors = { ordered: 'var(--amber)', received: 'var(--green)', draft: 'var(--text3)', cancelled: 'var(--red)' }
                return (
                  <div style={{ display: 'flex', flexDirection: 'column', gap: 3, alignItems: 'flex-start' }}>
                    <span style={{ background: (colors[r.status] || 'var(--text3)') + '18', color: colors[r.status] || 'var(--text3)', borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 }}>{r.status}</span>
                    {r.payment_status && r.status === 'received' && (
                      <span style={{
                        background: r.payment_status === 'paid' ? 'var(--green-bg)' : r.payment_status === 'owed' ? 'var(--red-bg)' : 'var(--amber-bg)',
                        color: r.payment_status === 'paid' ? 'var(--green)' : r.payment_status === 'owed' ? 'var(--red)' : 'var(--amber)',
                        borderRadius: 20, padding: '2px 8px', fontSize: 11, fontWeight: 700
                      }}>
                        {r.payment_status === 'paid' ? '✓ paid' : r.payment_status === 'owed' ? '⚠ owed' : '↕ split'}
                      </span>
                    )}
                  </div>
                )
              }
            },
            {
              key: 'actions', label: '', render: r => (
                <div style={{ display: 'flex', gap: 6 }}>
                  {r.status === 'ordered' && <>
                    <Btn size="sm" variant="ghost" onClick={e => { e.stopPropagation(); openEdit(r) }}>✏️ Edit</Btn>
                    <Btn size="sm" variant="success" loading={receiving === r.id} onClick={e => { e.stopPropagation(); openReceive(r) }}>✓ Receive</Btn>
                    <Btn size="sm" variant="danger" loading={cancelling === r.id} onClick={e => { e.stopPropagation(); cancelPO(r) }}>✕</Btn>
                  </>}
                  {r.status === 'cancelled' && (
                    <Btn size="sm" variant="danger" loading={deleting === r.id} onClick={e => { e.stopPropagation(); deletePO(r) }}>🗑 Delete</Btn>
                  )}
                  {r.status === 'received' && (
                    <div style={{ display: 'flex', gap: 6 }}>
                      <Btn size="sm" variant="ghost" onClick={e => { e.stopPropagation(); setSelected(r) }}>👁 View</Btn>
                      <Btn size="sm" variant="danger" loading={receiving === r.id} onClick={e => { e.stopPropagation(); reversePO(r) }}>↩ Reverse</Btn>
                    </div>
                  )}
                </div>
              )
            },
          ]}
          rows={pos}
          onRowClick={setSelected}
          emptyMsg="No purchase orders"
        />
      </Card>

      {/* PO Detail modal */}
      <Modal open={!!selected} onClose={() => setSelected(null)} title={selected?.po_number} width={540}>
        {selected && (
          <div>
            {/* Action bar — always visible at top */}
            <ActionBar actions={[
              { icon: '🖨', label: 'Print A4', color: 'var(--ink)', onClick: () => printPurchaseA4(selected) },
              selected.status === 'ordered' && { icon: '✏️', label: 'Edit PO', color: 'var(--blue)', onClick: () => { setSelected(null); openEdit(selected) } },
              selected.status === 'ordered' && { icon: '✓', label: 'Receive', color: 'var(--green)', filled: true, onClick: () => { setSelected(null); openReceive(selected) } },
              selected.status === 'ordered' && { icon: '✕', label: 'Cancel PO', color: 'var(--red)', onClick: () => { cancelPO(selected); setSelected(null) } },
              selected.status === 'received' && { icon: '↩', label: 'Reverse PO', color: 'var(--red)', onClick: () => reversePO(selected) },
              selected.status === 'cancelled' && { icon: '🗑', label: 'Delete', color: 'var(--red)', onClick: () => { deletePO(selected) } },
            ].filter(Boolean)} />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10, marginBottom: 16 }}>
              {[
                { l: 'Supplier', v: selected.suppliers?.name },
                { l: 'Status', v: selected.status },
                { l: 'Order Date', v: selected.order_date || '—' },
                { l: 'Received', v: selected.received_date || '—' },
              ].map(r => (
                <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                </div>
              ))}
            </div>
            {selected.purchase_order_items?.map((item, i) => (
              <div key={i} style={{ display: 'flex', justifyContent: 'space-between', padding: '9px 0', borderBottom: '1px solid var(--border)', fontSize: 14 }}>
                <div>
                  <div style={{ fontWeight: 700 }}>{item.products?.name}</div>
                  <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{item.qty_ordered} × {item.sale_unit} @ {fmt(item.unit_cost)}</div>
                </div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(item.line_total)}</div>
              </div>
            ))}
            <div style={{ marginTop: 14, display: 'flex', justifyContent: 'space-between', fontWeight: 900, fontSize: 18, borderTop: '2px solid var(--border)', paddingTop: 12 }}>
              <span>Total</span><span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(selected.total_amount)}</span>
            </div>
          </div>
        )}
      </Modal>

      {/* Create PO modal */}
      <Modal open={createModal} onClose={() => setCreateModal(false)} title="New Purchase Order" width={640}>
        <div style={{ display: 'flex', gap: 10, alignItems: 'flex-end', marginBottom: 16 }}>
          <div style={{ flex: 1, position: 'relative' }}>
            <label style={{ display: 'block', fontSize: 12, fontWeight: 700, color: 'var(--text2)', letterSpacing: 0.5, textTransform: 'uppercase', marginBottom: 5 }}>Supplier</label>
            <input
              placeholder="Search supplier..."
              style={{ width: '100%', padding: '10px 14px', background: 'var(--bg)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 14, fontWeight: 600, fontFamily: 'var(--font)', outline: 'none' }}
              value={suppliers.find(s => String(s.id) === String(suppId))?.name || ''}
              list="supplist"
              onChange={e => {
                const q = e.target.value.toLowerCase().trim()
                const found = suppliers.find(s => s.name.toLowerCase().includes(q))
                if (found) setSuppId(String(found.id))
              }}
              onFocus={e => e.target.style.borderColor = 'var(--accent)'}
              onBlur={e => e.target.style.borderColor = 'var(--border)'}
            />
            <datalist id="supplist">
              {suppliers.map(s => <option key={s.id} value={s.name} />)}
            </datalist>
          </div>
          <Btn variant="ghost" size="sm" onClick={() => setAddSupplierModal(true)} style={{ marginBottom: 1 }}>+ New</Btn>
        </div>
        <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Items</div>
        {!suppId ? (
          <div style={{ textAlign: 'center', padding: '30px', color: 'var(--text3)', background: 'var(--bg2)', borderRadius: 10, border: '2px dashed var(--border)' }}>
            <div style={{ fontSize: 32, marginBottom: 10 }}>👆</div>
            <div style={{ fontWeight: 700 }}>Select a supplier first to add items</div>
          </div>
        ) : (
          <PoItemEditor items={poItems} setItems={setPoItems} allProducts={allProducts} prodOpts={prodOpts} onAddBlank={() => {
            if (!products.length) return
            const first = products[0]
            setPoItems(p => [...p, { product_id: String(first.id), sale_unit: first.base_unit || 'piece', qty: 1, unit_cost: first.cost_price || 0 }])
          }} />
        )}
        <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 16, fontWeight: 800, fontSize: 16 }}>
          <span>Total</span>
          <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(poItems.reduce((s, i) => (s + (parseFloat(i.qty) || 0) * (parseFloat(i.unit_cost) || 0)), 0))}</span>
        </div>
        <Btn onClick={createPO} variant="primary" size="lg" style={{ width: '100%' }} loading={saving}>Create Purchase Order</Btn>
      </Modal>

      {/* Edit PO modal */}
      <Modal open={!!editModal} onClose={() => setEditModal(null)} title={`Edit — ${editModal?.po_number}`} width={640}>
        {editModal && (
          <div>
            <div style={{ marginBottom: 16, fontWeight: 800, fontSize: 13, color: 'var(--text2)', textTransform: 'uppercase', letterSpacing: 1 }}>Items</div>
            <PoItemEditor items={editItems} setItems={setEditItems} allProducts={allProducts} prodOpts={prodOpts} onAddBlank={() => {
              if (!products.length) return
              const first = products[0]
              setEditItems(p => [...p, { product_id: String(first.id), sale_unit: first.base_unit || 'piece', qty: 1, unit_cost: first.cost_price || 0 }])
            }} />
            <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 16, fontWeight: 800, fontSize: 16 }}>
              <span>Total</span>
              <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(editItems.reduce((s, i) => (s + (parseFloat(i.qty) || 0) * (parseFloat(i.unit_cost) || 0)), 0))}</span>
            </div>
            <Btn onClick={saveEdit} variant="primary" size="lg" style={{ width: '100%' }} loading={saving}>Save Changes</Btn>
          </div>
        )}
      </Modal>

      {/* Add Supplier modal */}
      <Modal open={addSupplierModal} onClose={() => setAddSupplierModal(false)} title="Add Supplier" width={400}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <Input label="Supplier Name *" value={suppForm.name} onChange={e => setSuppForm(f => ({ ...f, name: e.target.value }))} autoFocus />
          <Input label="Contact Person" value={suppForm.contact_person} onChange={e => setSuppForm(f => ({ ...f, contact_person: e.target.value }))} />
          <Input label="Phone" value={suppForm.phone} onChange={e => setSuppForm(f => ({ ...f, phone: e.target.value }))} />
          <Btn onClick={addSupplier} variant="primary" size="lg" style={{ width: '100%' }} loading={suppSaving}>Add Supplier</Btn>
        </div>
      </Modal>

      {/* Receive PO modal — choose payment type */}
      <Modal open={!!receiveModal} onClose={() => setReceiveModal(null)} title={`Receive — ${receiveModal?.po_number}`} width={460}>
        {receiveModal && (
          <div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: '14px 18px', marginBottom: 20, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
              <div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 700 }}>Supplier</div>
                <div style={{ fontWeight: 800, fontSize: 15 }}>{receiveModal.suppliers?.name}</div>
              </div>
              <div style={{ textAlign: 'right' }}>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 700 }}>Total Amount</div>
                <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: 'var(--ink)' }}>{fmt(receiveModal.total_amount)}</div>
              </div>
            </div>

            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Payment</div>
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 10, marginBottom: 16 }}>
              {[
                { id: 'paid', icon: '✅', label: 'Fully Paid', desc: 'Paid in full now', color: 'var(--green)' },
                { id: 'owed', icon: '⏳', label: 'Pay Later', desc: 'Add full amount to supplier balance', color: 'var(--red)' },
                { id: 'split', icon: '↕️', label: 'Split', desc: 'Part now, part later', color: 'var(--amber)' },
              ].map(m => (
                <button key={m.id} onClick={() => setPayType(m.id)} style={{
                  padding: '14px 10px', borderRadius: 12, cursor: 'pointer',
                  border: `3px solid ${payType === m.id ? m.color : 'var(--border)'}`,
                  background: payType === m.id ? m.color + '18' : 'var(--bg)',
                  display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 5,
                  fontFamily: 'var(--font)', transition: 'all 0.12s',
                }}>
                  <span style={{ fontSize: 22 }}>{m.icon}</span>
                  <span style={{ fontSize: 13, fontWeight: 800, color: payType === m.id ? m.color : 'var(--text2)' }}>{m.label}</span>
                  <span style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 600, textAlign: 'center', lineHeight: 1.3 }}>{m.desc}</span>
                </button>
              ))}
            </div>

            {payType === 'split' && (
              <div style={{ marginBottom: 16 }}>
                <Input label={`Amount Paying Now ₹ (of ${fmt(receiveModal.total_amount)})`}
                  type="number" min={0} max={receiveModal.total_amount} value={paidNow}
                  onChange={e => setPaidNow(e.target.value)} autoFocus
                />
                {paidNow && (
                  <div style={{ marginTop: 8, padding: '8px 12px', background: 'var(--amber-bg)', borderRadius: 8, fontSize: 13, fontWeight: 700, color: 'var(--amber)' }}>
                    ⏳ {fmt(parseFloat(receiveModal.total_amount) - (parseFloat(paidNow) || 0))} will be added to supplier balance
                  </div>
                )}
              </div>
            )}

            {payType === 'owed' && (
              <div style={{ marginBottom: 16, padding: '8px 12px', background: 'var(--red-bg)', borderRadius: 8, fontSize: 13, fontWeight: 700, color: 'var(--red)' }}>
                ⚠ {fmt(receiveModal.total_amount)} will be added to supplier owed balance
              </div>
            )}

            {(payType === 'paid' || payType === 'split') && (
              <>
                <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Payment Method</div>
                <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 8, marginBottom: 16 }}>
                  {[{ id: 'cash', icon: '💵', label: 'Cash' }, { id: 'upi', icon: '📱', label: 'UPI' }, { id: 'bank', icon: '🏦', label: 'Bank' }, { id: 'cheque', icon: '🎫', label: 'Cheque' }].map(m => (
                    <button key={m.id} onClick={() => setPayMethod(m.id)} style={{
                      padding: '10px 5px', borderRadius: 10, cursor: 'pointer', border: `2px solid ${payMethod === m.id ? 'var(--green)' : 'var(--border)'}`,
                      background: payMethod === m.id ? 'var(--green-bg)' : 'var(--bg)', display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 4,
                      fontFamily: 'var(--font)', transition: 'all 0.1s',
                    }}>
                      <span style={{ fontSize: 18 }}>{m.icon}</span>
                      <span style={{ fontSize: 11, fontWeight: 700, color: payMethod === m.id ? 'var(--green)' : 'var(--text2)' }}>{m.label}</span>
                    </button>
                  ))}
                </div>
                {(payMethod === 'bank' || payMethod === 'upi' || payMethod === 'cheque') && (
                  <div style={{ marginBottom: 16 }}>
                    <Input label={payMethod === 'cheque' ? "Cheque Number" : "Transaction ID / Ref"} value={refNum} onChange={e => setRefNum(e.target.value)} />
                  </div>
                )}
              </>
            )}

            <Btn onClick={confirmReceive} variant="success" size="lg" style={{ width: '100%' }} loading={!!receiving}>
              ✓ Confirm Receive
            </Btn>
          </div>
        )}
      </Modal>

      {/* Add Product modal */}
      <Modal open={addProductModal} onClose={() => setAddProductModal(false)} title="Add New Product" width={440}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <Input label="Product Name *" value={prodForm.name} onChange={e => setProdForm(f => ({ ...f, name: e.target.value }))} autoFocus />
          <Input label="Brand" value={prodForm.brand} onChange={e => setProdForm(f => ({ ...f, brand: e.target.value }))} />
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Select label="Base Unit" value={prodForm.base_unit} onChange={e => setProdForm(f => ({ ...f, base_unit: e.target.value }))} options={[{ value: 'piece', label: 'piece' }, { value: 'kg', label: 'kg' }, { value: 'box', label: 'box' }]} />
            <Input label="Sell Price ₹ *" type="number" value={prodForm.base_price} onChange={e => setProdForm(f => ({ ...f, base_price: e.target.value }))} />
          </div>
          <Input label="Cost Price ₹" type="number" value={prodForm.cost_price} onChange={e => setProdForm(f => ({ ...f, cost_price: e.target.value }))} />
          <Btn onClick={addProduct} variant="primary" size="lg" style={{ width: '100%' }} loading={prodSaving}>Add & Link Product</Btn>
        </div>
      </Modal>
    </div>
  )
}


// ── CUSTOMERS ─────────────────────────────────────────────────

export default Purchasing
