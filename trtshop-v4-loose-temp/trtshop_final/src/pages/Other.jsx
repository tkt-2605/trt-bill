// ── Shared imports ──────────────────────────────────────────────
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Select, Modal, Badge, fmt, PageHeader, Table, Spinner } from '../components/UI'
import toast from 'react-hot-toast'
import { BarChart, Bar, XAxis, YAxis, Tooltip, ResponsiveContainer, PieChart, Pie, Cell } from 'recharts'
import { useAuth } from '../store/authStore'

const UNITS = ['piece', 'box', 'sheet', 'metre', 'kg', 'litre', 'dozen', 'ream', 'packet', 'roll'].map(u => ({ value: u, label: u }))
const statusColor = s => s === 'out' ? 'var(--red)' : s === 'low' ? 'var(--amber)' : 'var(--green)'

async function logActivity(userId, action, entityType, entityId, details = null, old_values = null, new_values = null) {
  try {
    if (!userId) return
    await supabase.from('activity_log').insert({
      user_id: userId,
      action,
      entity_type: entityType,
      entity_id: entityId,
      details,
      old_values,
      new_values
    })
  } catch (_) {
    // Do not block the primary flow if audit logging fails.
  }
}

async function logCashMovement({ amount, direction, sourceType, sourceId = null, userId = null, paymentMethod = 'cash', reference = null, meta = {} }) {
  try {
    await supabase.rpc('record_cash_movement', {
      p_amount: amount,
      p_direction: direction,
      p_source_type: sourceType,
      p_source_id: sourceId,
      p_user_id: userId,
      p_payment_method: paymentMethod,
      p_reference: reference,
      p_meta: meta,
    })
  } catch (_) {
    // Migration may not exist in some environments; keep flow non-blocking with audit fallback.
    try {
      await supabase.from('activity_log').insert({
        user_id: userId,
        action: direction === 'in' ? 'CASH_IN' : 'CASH_OUT',
        entity_type: 'cash_counter',
        entity_id: sourceId,
        details: {
          amount,
          direction,
          source_type: sourceType,
          payment_method: paymentMethod,
          reference,
          ...meta,
        },
      })
    } catch (_) {}
  }
}

// ══════════════════════════════════════════════════════════════
// INVENTORY — Stock + Products + Supplier Links (3 tabs)
// ══════════════════════════════════════════════════════════════
export function Inventory({ initialTab }) {
  const { user } = useAuth()
  const [rows, setRows] = useState([])
  const [cats, setCats] = useState([])
  const [suppliers, setSuppliers] = useState([])
  const [loading, setLoading] = useState(true)
  const [search, setSearch] = useState('')
  const [tab, setTab] = useState(initialTab || 'stock') // 'stock' | 'products' | 'suppliers'

  // Stock adjust modal
  const [adjModal, setAdjModal] = useState(null)
  const [delta, setDelta] = useState('')
  const [adjNote, setAdjNote] = useState('')
  const [adjSaving, setAdjSaving] = useState(false)

  // Product detail modal
  const [detModal, setDetModal] = useState(null)

  // Add product modal
  const [addModal, setAddModal] = useState(false)
  const [form, setForm] = useState({ name: '', brand: '', category_id: '', base_unit: 'piece', base_price: '', cost_price: '', barcode: '', discount_ineligible: false })
  const [addSaving, setAddSaving] = useState(false)
  const [editProdModal, setEditProdModal] = useState(null)
  const [editProdForm, setEditProdForm] = useState({})
  const [editProdSaving, setEditProdSaving] = useState(false)
  const [editConvs, setEditConvs] = useState([]) // unit_conversions being edited
  const [newConv, setNewConv] = useState({ sale_unit: '', base_unit_qty: '' })
  const [editTiers, setEditTiers] = useState([]) // product_price_tiers being edited
  const [newTier, setNewTier] = useState({ label: '', min_base_qty: '', price_per_base_unit: '' })

  // Stock Ledger (embedded tab)
  const [ledgerSelected, setLedgerSelected] = useState(null)
  const [ledgerMovements, setLedgerMovements] = useState([])
  const [ledgerLoading, setLedgerLoading] = useState(false)

  async function openLedger(product) {
    setLedgerSelected(product)
    setLedgerLoading(true)
    const { data } = await supabase
      .from('stock_movements')
      .select('*')
      .eq('product_id', product.id)
      .order('created_at', { ascending: false })
      .limit(100)
    setLedgerMovements(data || [])
    setLedgerLoading(false)
  }

  const ledgerTypeColor = t => ({
    sale: 'var(--red)',
    purchase: 'var(--green)',
    adjustment: 'var(--blue)',
    return: 'var(--amber)',
  }[t] || 'var(--text2)')

  const ledgerWithBalance = [...ledgerMovements].reverse().reduce((acc, m, i) => {
    const prev = acc[i - 1]?.running ?? 0
    acc.push({ ...m, running: prev + parseFloat(m.quantity_change) })
    return acc
  }, []).reverse()

  // Supplier-product linking modal
  const [linkModal, setLinkModal] = useState(null) // product row
  const [productLinks, setProductLinks] = useState([]) // supplier_products rows for this product
  const [linkSaving, setLinkSaving] = useState(false)
  const [newLink, setNewLink] = useState({ supplier_id: '', cost_price: '', supplier_sku: '' })

  useEffect(() => {
    load()
    const subStock = supabase.channel('stock_sync')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'stock_movements' }, () => { load() })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'products' }, () => { load() })
      .subscribe()
    return () => { supabase.removeChannel(subStock) }
  }, [])

  async function load() {
    setLoading(true)
    const [stock, catsRes, details, supps] = await Promise.all([
      supabase.from('v_current_stock').select('*').order('name'),
      supabase.from('categories').select('*').order('name'),
      supabase.from('products')
        .select('id, hsn_code, discount_ineligible, categories(name), unit_conversions(*), product_price_tiers(*), profiles!products_updated_by_fkey(username, full_name)')
        .eq('is_active', true),
      supabase.from('suppliers').select('id,name').eq('is_active', true).order('name'),
    ])
    const detailMap = {}
      ; (details.data || []).forEach(d => { detailMap[d.id] = d })
    // Fetch supplier counts per product for the Suppliers tab
    const { data: suppLinks } = await supabase.from('supplier_products').select('product_id')
    const suppCountMap = {}
      ; (suppLinks || []).forEach(l => { suppCountMap[l.product_id] = (suppCountMap[l.product_id] || 0) + 1 })
    const enriched = (stock.data || []).map(row => {
      const id = row.product_id;
      return {
        ...row,
        id,
        categories: detailMap[id]?.categories,
        unit_conversions: detailMap[id]?.unit_conversions || [],
        product_price_tiers: detailMap[id]?.product_price_tiers || [],
        _supplierCount: suppCountMap[id] || 0,
        discount_ineligible: detailMap[id]?.discount_ineligible,
        hsn_code: detailMap[id]?.hsn_code,
        image_url: detailMap[id]?.image_url,
        updated_by: detailMap[id]?.profiles ? detailMap[id].profiles.full_name || detailMap[id].profiles.username : null,
      }
    })
    setRows(enriched)
    setCats(catsRes.data || [])
    setSuppliers(supps.data || [])
    setLoading(false)
  }

  // ── Adjust stock via RPC ──────────────────────────────────────
  async function adjustStock(add) {
    const qty = parseFloat(delta)
    if (!qty || qty <= 0) { toast.error('Enter a valid quantity'); return }
    setAdjSaving(true)
    const { error } = await supabase.rpc('adjust_stock', {
      p_product_id: adjModal.id,
      p_change: add ? qty : -qty,
      p_type: 'adjustment',
      p_notes: adjNote || (add ? `Manual add: ${qty}` : `Manual remove: ${qty}`),
      p_operator_id: user?.id || null,
    })
    setAdjSaving(false)
    if (error) { toast.error(error.message); return }
    toast.success(`Stock ${add ? 'added' : 'removed'}: ${qty} ${adjModal.base_unit}s`)
    setAdjModal(null); setDelta(''); setAdjNote(''); load()
  }

  // ── Add product ───────────────────────────────────────────────
  async function addProduct() {
    if (!form.name || !form.base_price) { toast.error('Name and price required'); return }
    setAddSaving(true)
    try {
      const { data: prod, error } = await supabase.from('products').insert({
        name: form.name, brand: form.brand || null,
        category_id: form.category_id ? parseInt(form.category_id) : null,
        base_unit: form.base_unit,
        base_price: parseFloat(form.base_price),
        cost_price: form.cost_price ? parseFloat(form.cost_price) : null,
        barcode: form.barcode || null,
        hsn_code: form.hsn_code || null,
        discount_ineligible: form.discount_ineligible,
        updated_by: user?.id || null,
      }).select().single()
      if (error) throw error


      // Unit conversions
      let allConvs = [...editConvs]
      if (newConv.sale_unit && parseFloat(newConv.base_unit_qty) > 0) allConvs.push({ ...newConv })
      const validConvs = allConvs.filter(c => c.sale_unit && parseFloat(c.base_unit_qty) > 0)
      if (validConvs.length > 0) {
        await supabase.from('unit_conversions').insert(validConvs.map(c => ({
          product_id: prod.id,
          sale_unit: c.sale_unit.trim(),
          base_unit_qty: parseFloat(c.base_unit_qty),
        })))
      }

      // Pricing tiers
      let allTiers = [...editTiers]
      if (newTier.label && parseFloat(newTier.min_base_qty) > 0 && parseFloat(newTier.price_per_base_unit) > 0) allTiers.push({ ...newTier })
      const validTiers = allTiers.filter(t => t.label && parseFloat(t.min_base_qty) > 0 && parseFloat(t.price_per_base_unit) > 0)
      if (validTiers.length > 0) {
        await supabase.from('product_price_tiers').insert(validTiers.map(t => ({
          product_id: prod.id,
          label: t.label.trim(),
          min_base_qty: parseFloat(t.min_base_qty),
          price_per_base_unit: parseFloat(t.price_per_base_unit),
        })))
      }

      toast.success('Product added!')
      setAddModal(false)
      setForm({ name: '', brand: '', category_id: '', base_unit: 'piece', base_price: '', cost_price: '', barcode: '', discount_ineligible: false })
      setEditConvs([]); setEditTiers([]); setNewConv({ sale_unit: '', base_unit_qty: '' }); setNewTier({ label: '', min_base_qty: '', price_per_base_unit: '' })
      load()
    } catch (e) { toast.error(e.message) }
    finally { setAddSaving(false) }
  }

  async function deleteProduct(product) {
    const { data: items } = await supabase
      .from('bill_items').select('id').eq('product_id', product.id).limit(1)
    // Always soft-delete (is_active=false) to preserve bill history
    await supabase.from('products').update({ is_active: false }).eq('id', product.id)
    toast.success(items?.length
      ? `${product.name} hidden (kept in bill history)`
      : `${product.name} deleted`)
    setDetModal(null); load()
  }

  async function saveEditProduct() {
    const f = editProdForm
    if (!f.name || !f.base_price) { toast.error('Name and price required'); return }
    setEditProdSaving(true)
    try {
      // D-05 FIX: Single atomic RPC — all 4 steps in one Postgres transaction
      // No more partial-update corruption if network drops mid-sequence
      let allConvs = [...editConvs]
      if (newConv.sale_unit && parseFloat(newConv.base_unit_qty) > 0) allConvs.push({ ...newConv })
      let allTiers = [...editTiers]
      if (newTier.label && parseFloat(newTier.min_base_qty) > 0 && parseFloat(newTier.price_per_base_unit) > 0) allTiers.push({ ...newTier })

      const payload = {
        id:                  editProdModal.id,
        name:                f.name,
        brand:               f.brand || '',
        barcode:             f.barcode || '',
        hsn_code:            f.hsn_code || '',
        base_price:          parseFloat(f.base_price),
        cost_price:          f.cost_price ? String(parseFloat(f.cost_price)) : '',
        discount_ineligible: !!f.discount_ineligible,
        reorder_level:       f.reorder_level !== undefined ? String(parseFloat(f.reorder_level) || 0) : undefined,
        conversions: allConvs
          .filter(c => c.sale_unit && parseFloat(c.base_unit_qty) > 0)
          .map(c => ({ sale_unit: c.sale_unit.trim(), base_unit_qty: String(parseFloat(c.base_unit_qty)) })),
        tiers: allTiers
          .filter(t => t.label && parseFloat(t.min_base_qty) > 0 && parseFloat(t.price_per_base_unit) > 0)
          .map(t => ({ label: t.label.trim(), min_base_qty: String(parseFloat(t.min_base_qty)), price_per_base_unit: String(parseFloat(t.price_per_base_unit)) })),
      }
      if (payload.reorder_level === undefined) delete payload.reorder_level

      const { data: result, error } = await supabase.rpc('update_product_atomic', { p_data: payload })
      if (error) throw error

      await logActivity(user?.id, 'EDIT_PRODUCT', 'product', editProdModal.id, { name: f.name })
      toast.success('Product updated!')
      setEditProdModal(null); setEditConvs([]); setEditTiers([])
      setNewConv({ sale_unit: '', base_unit_qty: '' })
      setNewTier({ label: '', min_base_qty: '', price_per_base_unit: '' })
      load()
    } catch (e) { toast.error(e.message) }
    finally { setEditProdSaving(false) }
  }


  // ── Supplier linking ──────────────────────────────────────────
  async function openLinkModal(product) {
    setLinkModal(product)
    setNewLink({ supplier_id: suppliers[0]?.id || '', cost_price: '', supplier_sku: '' })
    const { data } = await supabase
      .from('supplier_products')
      .select('*, suppliers(name)')
      .eq('product_id', product.id)
    setProductLinks(data || [])
  }

  async function addLink() {
    if (!newLink.supplier_id) { toast.error('Select a supplier'); return }
    setLinkSaving(true)
    const { error } = await supabase.from('supplier_products').upsert({
      supplier_id: parseInt(newLink.supplier_id),
      product_id: linkModal.id,
      cost_price: newLink.cost_price ? parseFloat(newLink.cost_price) : null,
      supplier_sku: newLink.supplier_sku || null,
      updated_by: user?.id || null,
    }, { onConflict: 'supplier_id,product_id' })
    if (error) { toast.error(error.message); setLinkSaving(false); return }
    toast.success('Supplier linked!')
    setNewLink({ supplier_id: suppliers[0]?.id || '', cost_price: '', supplier_sku: '' })
    // Refresh links
    const { data } = await supabase.from('supplier_products').select('*, suppliers(name)').eq('product_id', linkModal.id)
    setProductLinks(data || [])
    setLinkSaving(false)
  }

  async function removeLink(linkId) {
    await supabase.from('supplier_products').delete().eq('id', linkId)
    const { data } = await supabase.from('supplier_products').select('*, suppliers(name)').eq('product_id', linkModal.id)
    setProductLinks(data || [])
    toast.success('Supplier unlinked')
  }

  async function setPreferred(linkId) {
    // Clear all preferred for this product, then set this one
    await supabase.from('supplier_products').update({ is_preferred: false }).eq('product_id', linkModal.id)
    await supabase.from('supplier_products').update({ is_preferred: true }).eq('id', linkId)
    const { data } = await supabase.from('supplier_products').select('*, suppliers(name)').eq('product_id', linkModal.id)
    setProductLinks(data || [])
  }

  const filtered = rows.filter(p => !search
    || p.name.toLowerCase().includes(search.toLowerCase())
    || p.brand?.toLowerCase().includes(search.toLowerCase())
    || p.barcode?.includes(search))

  const catOpts = [{ value: '', label: 'No category' }, ...cats.map(c => ({ value: c.id, label: c.name }))]
  const suppOpts = suppliers.map(s => ({ value: s.id, label: s.name }))

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Inventory" sub={`${rows.length} products`}
        actions={<Btn onClick={() => setAddModal(true)} variant="primary">+ Add Product</Btn>}
      />

      {/* Summary cards */}
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 24 }}>
        {[
          { l: 'Total Products', v: rows.length, c: 'var(--blue)' },
          { l: 'In Stock', v: rows.filter(p => p.stock_status === 'ok').length, c: 'var(--green)' },
          { l: 'Low Stock', v: rows.filter(p => p.stock_status === 'low').length, c: 'var(--amber)' },
          { l: 'Out of Stock', v: rows.filter(p => p.stock_status === 'out').length, c: 'var(--red)' },
        ].map(s => (
          <Card key={s.l} style={{ padding: '16px 20px' }}>
            <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>{s.l}</div>
            <div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: s.c }}>{s.v}</div>
          </Card>
        ))}
      </div>

      {/* Tab + search */}
      <div style={{ display: 'flex', gap: 12, marginBottom: 16, alignItems: 'center' }}>
        <div style={{ display: 'flex', gap: 4, background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, padding: 4, flexShrink: 0 }}>
          {[
            { id: 'stock', label: '📦 Stock' },
            { id: 'products', label: '🏷️ Products' },
            { id: 'suppliers', label: '🏭 Suppliers' },
          ].map(t => (
            <button key={t.id} onClick={() => setTab(t.id)} style={{
              padding: '7px 14px', borderRadius: 7, border: 'none',
              background: tab === t.id ? 'var(--ink)' : 'transparent',
              color: tab === t.id ? '#fff' : 'var(--text2)',
              cursor: 'pointer', fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700,
            }}>{t.label}</button>
          ))}
        </div>
        <div style={{ position: 'relative', flex: 1 }}>
          <span style={{ position: 'absolute', left: 14, top: '50%', transform: 'translateY(-50%)' }}>🔍</span>
          <input value={search} onChange={e => setSearch(e.target.value)} placeholder="Search by name, brand or barcode…"
            style={{ width: '100%', padding: '11px 14px 11px 40px', background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, outline: 'none', color: 'var(--ink)' }}
            onFocus={e => e.target.style.borderColor = 'var(--accent)'}
            onBlur={e => e.target.style.borderColor = 'var(--border)'}
          />
        </div>
      </div>

      {/* ── STOCK TAB (with inline ledger) ── */}
      {tab === 'stock' && (
        <div style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          <Card>
            <Table loading={loading}
              columns={[
                {
                  key: 'name', label: 'Product', render: r => (
                    <div>
                      <div style={{ fontWeight: 700 }}>{r.name}</div>
                      <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div>
                    </div>
                  )
                },
                { key: 'base_unit', label: 'Unit', dim: true },
                {
                  key: 'qty', label: 'On Hand', right: true, render: r => (
                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 18, color: statusColor(r.stock_status) }}>{r.quantity_on_hand}</span>
                  )
                },
                {
                  key: 'status', label: 'Status', render: r => (
                    <span style={{ background: statusColor(r.stock_status) + '18', color: statusColor(r.stock_status), border: `1.5px solid ${statusColor(r.stock_status)}44`, borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 }}>
                      {r.stock_status?.toUpperCase()}
                    </span>
                  )
                },
                { key: 'reorder', label: 'Reorder At', right: true, mono: true, dim: true, render: r => r.reorder_level ?? '—' },
                {
                  key: 'actions', label: '', render: r => (
                    <div style={{ display: 'flex', gap: 6 }}>
                      <Btn size="sm" variant="ghost" onClick={e => { e.stopPropagation(); setDelta(''); setAdjNote(''); setAdjModal(r) }}>Adjust</Btn>
                      <Btn size="sm" variant={ledgerSelected?.id === r.id ? 'primary' : 'ghost'}
                        onClick={e => { e.stopPropagation(); ledgerSelected?.id === r.id ? setLedgerSelected(null) : openLedger(r) }}>
                        {ledgerSelected?.id === r.id ? '▲ Hide' : '📈 History'}
                      </Btn>
                    </div>
                  )
                },
              ]}
              rows={filtered} onRowClick={r => ledgerSelected?.id === r.id ? setLedgerSelected(null) : openLedger(r)} emptyMsg="No stock data"
            />
          </Card>

          {/* Inline movement history panel */}
          {ledgerSelected && (
            <Card className="fade-up">
              <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', padding: '14px 20px', borderBottom: '2px solid var(--border)' }}>
                <div>
                  <span style={{ fontWeight: 900, fontSize: 16 }}>{ledgerSelected.name}</span>
                  {ledgerSelected.brand && <span style={{ fontSize: 13, color: 'var(--text3)', fontWeight: 600, marginLeft: 8 }}>{ledgerSelected.brand}</span>}
                  <span style={{
                    marginLeft: 12, fontFamily: 'var(--mono)', fontWeight: 800, fontSize: 14,
                    color: ledgerSelected.stock_status === 'out' ? 'var(--red)' : ledgerSelected.stock_status === 'low' ? 'var(--amber)' : 'var(--green)'
                  }}>
                    {ledgerSelected.quantity_on_hand} {ledgerSelected.base_unit}s on hand
                  </span>
                </div>
                <Btn variant="ghost" size="sm" onClick={() => setLedgerSelected(null)}>✕ Close</Btn>
              </div>
              {ledgerLoading
                ? <div style={{ padding: 40, display: 'flex', justifyContent: 'center' }}><Spinner size={28} /></div>
                : ledgerWithBalance.length === 0
                  ? <div style={{ padding: '28px 20px', textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No movements recorded yet</div>
                  : <Table
                    columns={[
                      { key: 'created_at', label: 'Date', nowrap: true, dim: true, render: r => new Date(r.created_at).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit' }) },
                      {
                        key: 'movement_type', label: 'Type', render: r => (
                          <span style={{ background: ledgerTypeColor(r.movement_type) + '18', color: ledgerTypeColor(r.movement_type), borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 }}>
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
                    rows={ledgerWithBalance}
                    emptyMsg="No movements"
                  />
              }
            </Card>
          )}
        </div>
      )}

      {/* ── PRODUCTS TAB ── */}
      {tab === 'products' && (
        <Card>
          <Table loading={loading}
            columns={[
              {
                key: 'name', label: 'Product', render: r => (
                  <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                )
              },
              { key: 'category', label: 'Category', render: r => r.categories?.name || '—', dim: true },
              { key: 'base_unit', label: 'Unit', render: r => <Badge color="var(--blue)">{r.base_unit}</Badge> },
              { key: 'barcode', label: 'Barcode', mono: true, dim: true, render: r => r.barcode || '—' },
              { key: 'hsn_code', label: 'HSN', mono: true, dim: true, render: r => r.hsn_code || '—' },
              { key: 'base_price', label: 'Sell Price', right: true, mono: true, bold: true, render: r => fmt(r.base_price) },
              { key: 'cost_price', label: 'Cost Price', right: true, mono: true, dim: true, render: r => r.cost_price ? fmt(r.cost_price) : '—' },
            ]}
            rows={filtered} onRowClick={setDetModal} emptyMsg="No products yet"
          />
        </Card>
      )}

      {/* ── SUPPLIERS TAB — link products to suppliers ── */}
      {tab === 'suppliers' && (
        <Card>
          <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', fontSize: 13, color: 'var(--text2)', fontWeight: 600 }}>
            Click a product to view and manage its supplier links. One product can have multiple suppliers.
          </div>
          <Table loading={loading}
            columns={[
              {
                key: 'name', label: 'Product', render: r => (
                  <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                )
              },
              { key: 'base_unit', label: 'Unit', dim: true },
              { key: 'base_price', label: 'Sell Price', right: true, mono: true, render: r => fmt(r.base_price) },
              {
                key: 'suppliers_label', label: 'Suppliers', render: r => (
                  <span style={{ fontSize: 12, color: 'var(--text3)', fontStyle: r._supplierCount ? 'normal' : 'italic' }}>
                    {r._supplierCount ? `${r._supplierCount} supplier${r._supplierCount > 1 ? 's' : ''}` : 'None linked'}
                  </span>
                )
              },
              {
                key: 'link_btn', label: '', render: r => (
                  <Btn size="sm" variant="primary" onClick={e => { e.stopPropagation(); openLinkModal(r) }}>
                    🏭 Manage
                  </Btn>
                )
              },
            ]}
            rows={filtered} emptyMsg="No products"
          />
        </Card>
      )}

      {/* ── Adjust Stock modal ── */}
      <Modal open={!!adjModal} onClose={() => { setAdjModal(null); setDelta(''); setAdjNote('') }}
        title={`Adjust Stock — ${adjModal?.name}`} width={420}>
        {adjModal && (
          <div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: '14px 18px', marginBottom: 20, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
              <span style={{ color: 'var(--text2)', fontWeight: 700 }}>Current stock</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 26, color: statusColor(adjModal.stock_status) }}>
                {adjModal.quantity_on_hand} {adjModal.base_unit}s
              </span>
            </div>
            <Input label={`Quantity (${adjModal.base_unit}s)`} type="number" min={1} value={delta}
              onChange={e => setDelta(e.target.value)} style={{ marginBottom: 12 }} autoFocus />
            <Input label="Reason" value={adjNote} onChange={e => setAdjNote(e.target.value)}
              placeholder="e.g. Received 50 boxes, damaged stock…" style={{ marginBottom: 20 }} />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10 }}>
              <Btn onClick={() => adjustStock(true)} variant="success" style={{ justifyContent: 'center' }} loading={adjSaving}>+ Add Stock</Btn>
              <Btn onClick={() => adjustStock(false)} variant="danger" style={{ justifyContent: 'center' }} loading={adjSaving}>− Remove</Btn>
            </div>
          </div>
        )}
      </Modal>

      {/* ── Product detail modal ── */}
      <Modal open={!!detModal} onClose={() => setDetModal(null)} title={detModal?.name} width={580}>
        {detModal && (
          <div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10, marginBottom: 16 }}>
              {[
                { l: 'Brand', v: detModal.brand || '—' },
                { l: 'Category', v: detModal.categories?.name || '—' },
                { l: 'Base Unit', v: detModal.base_unit },
                { l: 'Barcode', v: detModal.barcode || '—' },
                { l: 'HSN Code', v: detModal.hsn_code || '—' },
                { l: 'Sell Price', v: fmt(detModal.base_price) },
                { l: 'Cost Price', v: detModal.cost_price ? fmt(detModal.cost_price) : '—' },
                { l: 'On Hand', v: <span style={{ color: statusColor(detModal.stock_status), fontWeight: 900 }}>{detModal.quantity_on_hand} {detModal.base_unit}s</span> },
                { l: 'Reorder At', v: `${detModal.reorder_level} ${detModal.base_unit}s` },
                { l: 'Discount', v: detModal.discount_ineligible ? <Badge color="var(--red)">Ineligible</Badge> : <Badge color="var(--green)">Eligible</Badge> },
              ].map(r => (
                <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                </div>
              ))}
              <div style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px', gridColumn: 'span 2' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>Last Updated By</div>
                <div style={{ fontSize: 14, fontWeight: 700 }}>
                  {detModal.profiles?.full_name || detModal.profiles?.username || 'System / Initial'}
                </div>
              </div>
            </div>
            {detModal.product_price_tiers?.length > 0 && (
              <>
                <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 8, textTransform: 'uppercase', letterSpacing: 1 }}>Pricing Tiers</div>
                <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 16 }}>
                  {detModal.product_price_tiers.map(t => (
                    <div key={t.id} style={{ background: 'var(--amber-bg)', border: '1.5px solid #d9770644', borderRadius: 10, padding: '8px 14px', fontSize: 13, fontWeight: 700 }}>
                      <span style={{ color: 'var(--amber)' }}>{t.label}</span>
                      <span style={{ color: 'var(--text3)', marginLeft: 6 }}>{t.min_base_qty}+ {detModal.base_unit}s @ {fmt(t.price_per_base_unit)}</span>
                    </div>
                  ))}
                </div>
              </>
            )}
            {detModal.unit_conversions?.length > 0 && (
              <>
                <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 8, textTransform: 'uppercase', letterSpacing: 1 }}>Pack Formats</div>
                <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 16 }}>
                  {detModal.unit_conversions.map(u => (
                    <div key={u.id} style={{ background: 'var(--blue-bg)', border: '1.5px solid #3b82f644', borderRadius: 10, padding: '8px 14px', fontSize: 13, fontWeight: 700 }}>
                      <span style={{ color: 'var(--blue)' }}>{u.sale_unit}</span>
                      <span style={{ color: 'var(--text3)', marginLeft: 6 }}>= {u.base_unit_qty} {detModal.base_unit}s</span>
                    </div>
                  ))}
                </div>
              </>
            )}
            <ActionBar actions={[
              {
                icon: '✏️', label: 'Edit', color: 'var(--blue)', onClick: () => {
                  setEditProdForm({
                    name: detModal.name, brand: detModal.brand || '', barcode: detModal.barcode || '',
                    hsn_code: detModal.hsn_code || '',
                    base_price: detModal.base_price, cost_price: detModal.cost_price || '',
                    reorder_level: detModal.reorder_level || '',
                    discount_ineligible: !!detModal.discount_ineligible,
                  })
                  setEditConvs((detModal.unit_conversions || []).map(u => ({ id: u.id, sale_unit: u.sale_unit, base_unit_qty: String(u.base_unit_qty) })))
                  setEditTiers((detModal.product_price_tiers || []).map(t => ({ id: t.id, label: t.label, min_base_qty: String(t.min_base_qty), price_per_base_unit: String(t.price_per_base_unit) })))
                  setNewConv({ sale_unit: '', base_unit_qty: '' })
                  setNewTier({ label: '', min_base_qty: '', price_per_base_unit: '' })
                  setEditProdModal(detModal); setDetModal(null)
                }
              },
              { icon: '📦', label: 'Adjust Stock', color: 'var(--ink)', onClick: () => { setDetModal(null); setDelta(''); setAdjNote(''); setAdjModal(detModal) } },
              { icon: '🏭', label: 'Suppliers', color: 'var(--green)', onClick: () => { setDetModal(null); openLinkModal(detModal) } },
              { icon: '🗑', label: 'Delete', color: 'var(--red)', onClick: () => deleteProduct(detModal) },
            ]} />
          </div>
        )}
      </Modal>

      {/* ── Edit Product modal ── */}
      <Modal open={!!editProdModal} onClose={() => { setEditProdModal(null); setEditConvs([]) }} title={`Edit — ${editProdModal?.name}`} width={520}>
        {editProdModal && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
            <Input label="Product Name *" value={editProdForm.name || ''} onChange={e => setEditProdForm(f => ({ ...f, name: e.target.value }))} autoFocus />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr', gap: 12 }}>
              <Input label="Brand" value={editProdForm.brand || ''} onChange={e => setEditProdForm(f => ({ ...f, brand: e.target.value }))} />
              <Input label="Barcode" value={editProdForm.barcode || ''} onChange={e => setEditProdForm(f => ({ ...f, barcode: e.target.value }))} />
              <Input label="HSN Code" value={editProdForm.hsn_code || ''} onChange={e => setEditProdForm(f => ({ ...f, hsn_code: e.target.value }))} placeholder="e.g. 6205" />
            </div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr', gap: 12 }}>
              <Input label="Selling Price ₹ *" type="number" min={0} step={0.5} value={editProdForm.base_price || ''} onChange={e => setEditProdForm(f => ({ ...f, base_price: e.target.value }))} />
              <Input label="Cost Price ₹" type="number" min={0} step={0.5} value={editProdForm.cost_price || ''} onChange={e => setEditProdForm(f => ({ ...f, cost_price: e.target.value }))} />
              <Input label="Reorder At" type="number" min={0} value={editProdForm.reorder_level || ''} onChange={e => setEditProdForm(f => ({ ...f, reorder_level: e.target.value }))} placeholder="0" />
            </div>
            <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
              <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Loyalty Discounts</div>
              <input type="checkbox" checked={editProdForm.discount_ineligible} onChange={e => setEditProdForm(f => ({ ...f, discount_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
            </div>

            {/* Unit conversions editor */}
            <div style={{ borderTop: '2px solid var(--border)', paddingTop: 14 }}>
              <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>
                Pack / Bundle Formats
              </div>
              <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginBottom: 10 }}>
                Base unit: <strong style={{ color: 'var(--ink)' }}>{editProdModal.base_unit}</strong> — add pack sizes (e.g. ream = 500 {editProdModal.base_unit}s)
              </div>

              {/* Existing conversions */}
              {editConvs.map((c, idx) => (
                <div key={idx} style={{ display: 'grid', gridTemplateColumns: '1fr 1fr auto', gap: 8, marginBottom: 8, alignItems: 'flex-end' }}>
                  <Input label={idx === 0 ? 'Pack Name' : ''}
                    value={c.sale_unit}
                    onChange={e => setEditConvs(v => v.map((x, j) => j === idx ? { ...x, sale_unit: e.target.value } : x))}
                    placeholder={`e.g. ream, box, dozen`}
                  />
                  <Input label={idx === 0 ? `Qty in ${editProdModal.base_unit}s` : ''} type="number" min={1}
                    value={c.base_unit_qty}
                    onChange={e => setEditConvs(v => v.map((x, j) => j === idx ? { ...x, base_unit_qty: e.target.value } : x))}
                    placeholder={`e.g. 500`}
                  />
                  <button onClick={() => setEditConvs(v => v.filter((_, j) => j !== idx))}
                    style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 6, width: 34, height: 38, cursor: 'pointer', color: 'var(--red)', fontSize: 16, marginBottom: 1 }}>✕</button>
                </div>
              ))}

              {/* Add new conversion row */}
              <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr auto', gap: 8, alignItems: 'flex-end' }}>
                <Input label={editConvs.length === 0 ? 'Pack Name' : ''} value={newConv.sale_unit}
                  onChange={e => setNewConv(n => ({ ...n, sale_unit: e.target.value }))}
                  placeholder={`e.g. ream, box`}
                />
                <Input label={editConvs.length === 0 ? `Qty in ${editProdModal.base_unit}s` : ''} type="number" min={1}
                  value={newConv.base_unit_qty}
                  onChange={e => setNewConv(n => ({ ...n, base_unit_qty: e.target.value }))}
                  placeholder={`e.g. 500`}
                />
                <Btn variant="ghost" size="sm" style={{ marginBottom: 1 }}
                  onClick={() => {
                    if (!newConv.sale_unit || !newConv.base_unit_qty) return
                    setEditConvs(v => [...v, { sale_unit: newConv.sale_unit, base_unit_qty: newConv.base_unit_qty }])
                    setNewConv({ sale_unit: '', base_unit_qty: '' })
                  }}>+ Add</Btn>
              </div>
            </div>

            {/* Tiered pricing editor */}
            <div style={{ borderTop: '2px solid var(--border)', paddingTop: 14, marginBottom: 14 }}>
              <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>
                Quantity-Based Tiered Pricing
              </div>
              <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginBottom: 10 }}>
                Set different prices for bulk quantities (e.g. 10+ {editProdModal.base_unit}s @ {fmt(editProdForm.base_price - 1)})
              </div>

              {/* Existing tiers */}
              {editTiers.map((t, idx) => (
                <div key={idx} style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr auto', gap: 8, marginBottom: 8, alignItems: 'flex-end' }}>
                  <Input label={idx === 0 ? 'Label' : ''} value={t.label} onChange={e => setEditTiers(v => v.map((x, j) => j === idx ? { ...x, label: e.target.value } : x))} placeholder="e.g. Wholesale" />
                  <Input label={idx === 0 ? 'Min Qty' : ''} type="number" min={1} value={t.min_base_qty} onChange={e => setEditTiers(v => v.map((x, j) => j === idx ? { ...x, min_base_qty: e.target.value } : x))} placeholder="10" />
                  <Input label={idx === 0 ? 'Unit Price ₹' : ''} type="number" min={0} step={0.5} value={t.price_per_base_unit} onChange={e => setEditTiers(v => v.map((x, j) => j === idx ? { ...x, price_per_base_unit: e.target.value } : x))} placeholder="9.00" />
                  <button onClick={() => setEditTiers(v => v.filter((_, j) => j !== idx))} style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 6, width: 34, height: 38, cursor: 'pointer', color: 'var(--red)', fontSize: 16, marginBottom: 1 }}>✕</button>
                </div>
              ))}

              {/* Add new tier row */}
              <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr auto', gap: 8, alignItems: 'flex-end' }}>
                <Input label={editTiers.length === 0 ? 'Label' : ''} value={newTier.label} onChange={e => setNewTier(n => ({ ...n, label: e.target.value }))} placeholder="e.g. Bulk" />
                <Input label={editTiers.length === 0 ? 'Min Qty' : ''} type="number" min={1} value={newTier.min_base_qty} onChange={e => setNewTier(n => ({ ...n, min_base_qty: e.target.value }))} placeholder="10" />
                <Input label={editTiers.length === 0 ? 'Unit Price ₹' : ''} type="number" min={0} step={0.5} value={newTier.price_per_base_unit} onChange={e => setNewTier(n => ({ ...n, price_per_base_unit: e.target.value }))} placeholder="9.00" />
                <Btn variant="ghost" size="sm" style={{ marginBottom: 1 }} onClick={() => {
                  if (!newTier.label || !newTier.min_base_qty || !newTier.price_per_base_unit) return
                  setEditTiers(v => [...v, { ...newTier }])
                  setNewTier({ label: '', min_base_qty: '', price_per_base_unit: '' })
                }}>+ Add</Btn>
              </div>
            </div>

            <Btn onClick={saveEditProduct} variant="primary" size="lg" style={{ width: '100%' }} loading={editProdSaving}>Save Changes</Btn>
          </div>
        )}
      </Modal>

      {/* ── Supplier linking modal ── */}
      <Modal open={!!linkModal} onClose={() => { setLinkModal(null); setProductLinks([]) }}
        title={`Suppliers — ${linkModal?.name}`} width={540}>
        {linkModal && (
          <div>
            {/* Existing links */}
            {productLinks.length === 0 ? (
              <div style={{ textAlign: 'center', padding: '20px 0', color: 'var(--text3)', fontWeight: 600, marginBottom: 16 }}>
                No suppliers linked yet
              </div>
            ) : (
              <div style={{ marginBottom: 20 }}>
                <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 10 }}>
                  Linked Suppliers ({productLinks.length})
                </div>
                {productLinks.map(link => (
                  <div key={link.id} style={{
                    display: 'flex', alignItems: 'center', gap: 12, padding: '12px 14px',
                    background: 'var(--bg3)', borderRadius: 10, marginBottom: 8,
                    border: link.is_preferred ? '2px solid var(--green)' : '2px solid var(--border)',
                  }}>
                    <div style={{ flex: 1 }}>
                      <div style={{ fontWeight: 800, fontSize: 14, display: 'flex', alignItems: 'center', gap: 8 }}>
                        {link.suppliers?.name}
                        {link.is_preferred && (
                          <span style={{ background: 'var(--green)', color: '#fff', borderRadius: 20, fontSize: 10, padding: '2px 8px', fontWeight: 700 }}>★ Preferred</span>
                        )}
                      </div>
                      <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>
                        {link.cost_price ? `Cost: ${fmt(link.cost_price)}` : 'No cost set'}
                        {link.supplier_sku ? ` · SKU: ${link.supplier_sku}` : ''}
                      </div>
                    </div>
                    <div style={{ display: 'flex', gap: 6 }}>
                      {!link.is_preferred && (
                        <button onClick={() => setPreferred(link.id)}
                          style={{ background: 'var(--green-bg)', border: '1.5px solid var(--green)', color: 'var(--green)', borderRadius: 8, padding: '5px 10px', cursor: 'pointer', fontSize: 12, fontWeight: 700, fontFamily: 'var(--font)' }}>
                          ★ Set Preferred
                        </button>
                      )}
                      <button onClick={() => removeLink(link.id)}
                        style={{ background: 'var(--red-bg)', border: '1.5px solid var(--red)', color: 'var(--red)', borderRadius: 8, padding: '5px 10px', cursor: 'pointer', fontSize: 12, fontWeight: 700, fontFamily: 'var(--font)' }}>
                        ✕ Remove
                      </button>
                    </div>
                  </div>
                ))}
              </div>
            )}

            {/* Add new link */}
            <div style={{ borderTop: '2px solid var(--border)', paddingTop: 16 }}>
              <div style={{ fontSize: 13, fontWeight: 800, color: 'var(--text2)', marginBottom: 12, textTransform: 'uppercase', letterSpacing: 0.5 }}>
                + Link a Supplier
              </div>
              <div style={{ display: 'grid', gridTemplateColumns: '2fr 1fr 1fr', gap: 10, marginBottom: 12 }}>
                <Select label="Supplier" value={newLink.supplier_id}
                  onChange={e => setNewLink(l => ({ ...l, supplier_id: e.target.value }))}
                  options={suppOpts.filter(s => !productLinks.find(l => l.supplier_id === parseInt(s.value)))}
                />
                <Input label="Their Cost ₹" type="number" min={0} step={0.5}
                  value={newLink.cost_price}
                  onChange={e => setNewLink(l => ({ ...l, cost_price: e.target.value }))}
                  placeholder="0.00"
                />
                <Input label="Supplier SKU"
                  value={newLink.supplier_sku}
                  onChange={e => setNewLink(l => ({ ...l, supplier_sku: e.target.value }))}
                  placeholder="Optional"
                />
              </div>
              <Btn onClick={addLink} variant="primary" style={{ width: '100%' }} loading={linkSaving}>
                Link Supplier
              </Btn>
            </div>
          </div>
        )}
      </Modal>

      {/* ── Add Product modal ── */}
      <Modal open={addModal} onClose={() => setAddModal(false)} title="Add Product" width={460}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <Input label="Product Name *" value={form.name} onChange={e => setForm(f => ({ ...f, name: e.target.value }))} autoFocus />
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Input label="Brand" value={form.brand} onChange={e => setForm(f => ({ ...f, brand: e.target.value }))} />
            <Select label="Category" value={form.category_id} onChange={e => setForm(f => ({ ...f, category_id: e.target.value }))} options={catOpts} />
          </div>
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr', gap: 12 }}>
            <Select label="Base Unit" value={form.base_unit} onChange={e => setForm(f => ({ ...f, base_unit: e.target.value }))} options={UNITS} />
            <Input label="Barcode" value={form.barcode} onChange={e => setForm(f => ({ ...f, barcode: e.target.value }))} placeholder="Scan..." />
            <Input label="HSN Code" value={form.hsn_code} onChange={e => setForm(f => ({ ...f, hsn_code: e.target.value }))} placeholder="6205" />
          </div>
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Input label="Selling Price ₹ *" type="number" min={0} step={0.5} value={form.base_price} onChange={e => setForm(f => ({ ...f, base_price: e.target.value }))} />
            <Input label="Cost Price ₹" type="number" min={0} step={0.5} value={form.cost_price} onChange={e => setForm(f => ({ ...f, cost_price: e.target.value }))} />
          </div>
          <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
            <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Loyalty Discounts</div>
            <input type="checkbox" checked={form.discount_ineligible} onChange={e => setForm(f => ({ ...f, discount_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
          </div>

          <div style={{ borderTop: '2px solid var(--border)', paddingTop: 14 }}>
            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 12, textTransform: 'uppercase', letterSpacing: 1 }}>Pack Sizes & Tiers</div>
            
            {/* Conversations Reuse UI pattern from edit modal */}
            {editConvs.map((u, idx) => (
              <div key={idx} style={{ display: 'grid', gridTemplateColumns: '1.5fr 1fr auto', gap: 8, marginBottom: 8, alignItems: 'center' }}>
                <div style={{ padding: '8px 12px', background: 'var(--blue-bg)', color: 'var(--blue)', borderRadius: 8, fontSize: 13, fontWeight: 700 }}>{u.sale_unit} = {u.base_unit_qty} {form.base_unit}s</div>
                <button onClick={() => setEditConvs(v => v.filter((_, j) => j !== idx))} style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 6, width: 34, height: 34, cursor: 'pointer', color: 'var(--red)' }}>✕</button>
              </div>
            ))}
            <div style={{ display: 'grid', gridTemplateColumns: '1.5fr 1fr auto', gap: 8, alignItems: 'flex-end', marginBottom: 16 }}>
              <Input label="Pack Name" value={newConv.sale_unit} onChange={e => setNewConv(n => ({ ...n, sale_unit: e.target.value }))} placeholder="e.g. box" />
              <Input label={`Qty in ${form.base_unit}s`} type="number" min={1} value={newConv.base_unit_qty} onChange={e => setNewConv(n => ({ ...n, base_unit_qty: e.target.value }))} placeholder="12" />
              <Btn variant="ghost" size="sm" onClick={() => {
                if (!newConv.sale_unit || !newConv.base_unit_qty) return
                setEditConvs(v => [...v, { ...newConv }])
                setNewConv({ sale_unit: '', base_unit_qty: '' })
              }}>+ Add</Btn>
            </div>

            {/* Price Tiers Reuse UI pattern from edit modal */}
            {editTiers.map((t, idx) => (
              <div key={idx} style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr auto', gap: 8, marginBottom: 8, alignItems: 'center' }}>
                <div style={{ padding: '8px 10px', background: 'var(--amber-bg)', color: 'var(--amber)', borderRadius: 8, fontSize: 12, fontWeight: 700 }} className="truncate">{t.label}: {t.min_base_qty}+ @ {fmt(t.price_per_base_unit)}</div>
                <button onClick={() => setEditTiers(v => v.filter((_, j) => j !== idx))} style={{ background: 'var(--red-bg)', border: 'none', borderRadius: 6, width: 34, height: 34, cursor: 'pointer', color: 'var(--red)' }}>✕</button>
              </div>
            ))}
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr auto', gap: 8, alignItems: 'flex-end', marginBottom: 20 }}>
              <Input label="Tier Label" value={newTier.label} onChange={e => setNewTier(n => ({ ...n, label: e.target.value }))} placeholder="Bulk" />
              <Input label="Min Qty" type="number" value={newTier.min_base_qty} onChange={e => setNewTier(n => ({ ...n, min_base_qty: e.target.value }))} />
              <Input label="Unit Price ₹" type="number" value={newTier.price_per_base_unit} onChange={e => setNewTier(n => ({ ...n, price_per_base_unit: e.target.value }))} />
              <Btn variant="ghost" size="sm" onClick={() => {
                if (!newTier.label || !newTier.min_base_qty || !newTier.price_per_base_unit) return
                setEditTiers(v => [...v, { ...newTier }])
                setNewTier({ label: '', min_base_qty: '', price_per_base_unit: '' })
              }}>+ Add</Btn>
            </div>
          </div>

          <Btn onClick={addProduct} variant="primary" size="lg" style={{ width: '100%' }} loading={addSaving}>Add Product</Btn>
        </div>
      </Modal>
    </div>
  )
}

// Backward compat aliases
export function Stock() { return <Inventory /> }
export function Products() { return <Inventory /> }


// ── PoItemEditor — must be at module level, NOT inside a component ──
// Defining it inside a component causes React to remount it on every render (white screen)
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
                      <select
                        value={item.product_id || ''}
                        onChange={e => {
                          const nextId = e.target.value
                          const found = allProducts.find(p => String(p.id) === String(nextId))
                          setItems(p => p.map((x, idx) => idx === i ? {
                            ...x,
                            product_id: nextId,
                            sale_unit: found?.base_unit || x.sale_unit || 'piece',
                            unit_cost: found?.cost_price || 0,
                          } : x))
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
                          cursor: 'pointer',
                        }}
                        onFocus={e => e.target.style.borderColor = 'var(--accent)'}
                        onBlur={e => e.target.style.borderColor = 'var(--border)'}
                      >
                        <option value="">Select product...</option>
                        {prodOpts.map(opt => <option key={opt.value} value={opt.value}>{opt.label}</option>)}
                      </select>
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


// Visible action buttons bar shown at the top of every detail modal
function ActionBar({ actions }) {
  return (
    <div style={{
      display: 'flex', gap: 8, flexWrap: 'wrap',
      padding: '10px 14px', marginBottom: 16,
      background: 'var(--bg3)', borderRadius: 10,
      border: '1.5px solid var(--border)',
    }}>
      {actions.map((a, i) => a && (
        <button key={i} onClick={a.onClick} disabled={a.disabled}
          style={{
            display: 'flex', alignItems: 'center', gap: 6,
            padding: '8px 16px', borderRadius: 8, cursor: a.disabled ? 'not-allowed' : 'pointer',
            border: `2px solid ${a.color || 'var(--border)'}`,
            background: a.filled ? (a.color || 'var(--accent)') : (a.color ? a.color + '15' : 'var(--bg2)'),
            color: a.filled ? '#fff' : (a.color || 'var(--text)'),
            fontSize: 13, fontWeight: 800, fontFamily: 'var(--font)',
            opacity: a.disabled ? 0.5 : 1,
          }}>
          {a.icon} {a.label}
        </button>
      ))}
    </div>
  )
}

// ── PURCHASING ────────────────────────────────────────────────
export function Purchasing() {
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

  function printPurchaseA4(po) {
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
        <td>${esc(item.products?.name || '')}</td>
        <td>${esc(item.sale_unit)}</td>
        <td style="text-align:right">${esc(item.qty_ordered)}</td>
        <td style="text-align:right">${esc(fmt(item.unit_cost))}</td>
        <td style="text-align:right">${esc(fmt(item.line_total))}</td>
      </tr>
    `).join('')

    const html = `<!doctype html>
<html>
<head>
  <meta charset="utf-8" />
  <title>Purchase Bill ${esc(po.po_number)}</title>
  <style>
    @page { size: A4; margin: 12mm; }
    body { font-family: Arial, sans-serif; color: #222; margin: 0; }
    .doc { width: 100%; }
    .head { display: flex; justify-content: space-between; margin-bottom: 14px; }
    .brand { font-size: 28px; font-weight: 800; letter-spacing: 1px; }
    .subtitle { font-size: 12px; color: #666; }
    .meta { font-size: 12px; }
    .meta b { color: #111; }
    h2 { margin: 10px 0 12px; font-size: 18px; }
    table { width: 100%; border-collapse: collapse; font-size: 12px; }
    th, td { border: 1px solid #d9d9d9; padding: 8px; }
    th { background: #f5f5f5; text-align: left; }
    .totals { margin-top: 10px; width: 320px; margin-left: auto; font-size: 12px; }
    .totals .r { display: flex; justify-content: space-between; padding: 5px 0; border-bottom: 1px dashed #ddd; }
    .totals .r.total { font-weight: 700; font-size: 14px; border-bottom: 2px solid #222; }
    .note { margin-top: 24px; font-size: 11px; color: #666; }
  </style>
</head>
<body>
  <div class="doc">
    <div class="head">
      <div>
        <div class="brand">TRT</div>
        <div class="subtitle">Purchase Bill / PO Document</div>
      </div>
      <div class="meta">
        <div><b>PO No:</b> ${esc(po.po_number)}</div>
        <div><b>Order Date:</b> ${esc(po.order_date || '-')}</div>
        <div><b>Received Date:</b> ${esc(po.received_date || '-')}</div>
        <div><b>Status:</b> ${esc(String(po.status || '').toUpperCase())}</div>
      </div>
    </div>

    <h2>Supplier Details</h2>
    <div class="meta" style="margin-bottom: 12px;">
      <div><b>Supplier:</b> ${esc(po.suppliers?.name || '-')}</div>
    </div>

    <h2>Items</h2>
    <table>
      <thead>
        <tr>
          <th style="width: 40px;">#</th>
          <th>Item</th>
          <th style="width: 80px;">Unit</th>
          <th style="width: 80px; text-align:right;">Qty</th>
          <th style="width: 120px; text-align:right;">Unit Cost</th>
          <th style="width: 120px; text-align:right;">Line Total</th>
        </tr>
      </thead>
      <tbody>${rows}</tbody>
    </table>

    <div class="totals">
      <div class="r total"><span>Total Value</span><span>${esc(fmt(po.total_amount || 0))}</span></div>
    </div>

    <div class="note">
      This is a system-generated purchase document.
    </div>
  </div>
</body>
</html>`

    const w = window.open('', '_blank', 'width=900,height=900')
    if (!w) { toast.error('Popup blocked. Please allow popups to print purchase bill.'); return }
    w.document.open()
    w.document.write(html)
    w.document.close()
    setTimeout(() => {
      w.focus()
      w.print()
    }, 180)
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
export function Customers() {
  const { user } = useAuth()
  const [customers, setCustomers] = useState([])
  const [loading, setLoading] = useState(true)
  const [selected, setSelected] = useState(null)
  const [custBills, setCustBills] = useState([])
  const [addModal, setAddModal] = useState(false)
  const [form, setForm] = useState({ name: '', phone: '', address: '', credit_limit: '0' })
  const [saving, setSaving] = useState(false)
  const [editModal, setEditModal] = useState(null)
  const [editForm, setEditForm] = useState({})
  const [editSaving, setEditSaving] = useState(false)
  const [confirmModal, setConfirmModal] = useState(null)
  const [creditOnly, setCreditOnly] = useState(false)
  const [previewingBill, setPreviewingBill] = useState(null) // ID of bill being previewed
  const [billItems, setBillItems] = useState([]) // items for the previewing bill
  const [loadingBill, setLoadingBill] = useState(false)
  const [loyaltyLedger, setLoyaltyLedger] = useState([]) // D-02: loyalty audit trail
  const [showLoyalty, setShowLoyalty] = useState(false)

  // Promo settings
  const [promoModal, setPromoModal] = useState(false)
  const [promoForm, setPromoForm] = useState({ is_active: true, threshold_amount: 5000, discount_percent: 5, points_earn_rate: 1, points_expiry_days: 90, thermal_printer_name: '' })
  const [promoSaving, setPromoSaving] = useState(false)

  const normalizePhone = (v) => (v || '').replace(/\s+/g, '').trim()

  useEffect(() => {
    load()
    const subCust = supabase.channel('cust_sync')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'customers' }, payload => {
        load()
      })
      .subscribe()
    return () => { supabase.removeChannel(subCust) }
  }, [])

  async function load() {
    setLoading(true)
    const { data } = await supabase.from('customers').select('*, profiles!customers_updated_by_fkey(username, full_name)').neq('id', 1).eq('is_active', true).order('name')
    setCustomers(data || [])
    setLoading(false)
  }

  async function openCust(c) {
    setSelected(c)
    setPreviewingBill(null)
    setBillItems([])
    setLoyaltyLedger([])
    setShowLoyalty(false)
    const [billsRes, loyaltyRes] = await Promise.all([
      supabase.from('bills')
        .select('id, bill_number, bill_date, total_amount, status, subtotal, discount, points_added, points_used, payments(method, amount)')
        .eq('customer_id', c.id)
        .neq('status', 'cancelled')
        .order('created_at', { ascending: false })
        .limit(10),
      // D-02: fetch loyalty audit trail
      supabase.from('loyalty_ledger')
        .select('id, entry_type, points_change, balance_after, notes, created_at, bills(bill_number)')
        .eq('customer_id', c.id)
        .order('created_at', { ascending: false })
        .limit(30)
    ])
    setCustBills(billsRes.data || [])
    setLoyaltyLedger(loyaltyRes.data || [])
  }

  async function fetchBillItems(bill) {
    if (previewingBill === bill.id) {
      setPreviewingBill(null)
      return
    }
    setLoadingBill(true)
    setPreviewingBill(bill.id)
    const { data } = await supabase.from('bill_items')
      .select('*, products(name)')
      .eq('bill_id', bill.id)
    setBillItems(data || [])
    setLoadingBill(false)
  }

  async function addCustomer() {
    if (!form.name) { toast.error('Name required'); return }
    const nextLimit = Math.max(0, parseFloat(form.credit_limit) || 0)
    const nextPhone = normalizePhone(form.phone)

    if (nextPhone) {
      const { data: dup } = await supabase
        .from('customers')
        .select('id,name,phone')
        .eq('phone', nextPhone)
        .limit(1)
      if (dup?.length) {
        toast.error(`Phone already exists for ${dup[0].name}`)
        return
      }
    }

    setSaving(true)
    const { data: inserted, error } = await supabase.from('customers').insert({
      name: form.name, phone: nextPhone || null,
      email: form.email || null,
      address: form.address || null,
      credit_limit: nextLimit,
      updated_by: user?.id || null,
      balance: 0,
    }).select().single()
    if (error) { toast.error(error.message); setSaving(false); return }
    await logActivity(user?.id, 'CREATE_CUSTOMER', 'customer', inserted?.id, {
      name: form.name,
      phone: nextPhone || null,
      credit_limit: nextLimit,
    })
    toast.success('Customer added!')
    setAddModal(false)
    setForm({ name: '', phone: '', address: '', credit_limit: '0' })
    load(); setSaving(false)
  }

  async function saveEdit() {
    const nextLimit = Math.max(0, parseFloat(editForm.credit_limit) || 0)
    const nextPhone = normalizePhone(editForm.phone)

    if (nextPhone) {
      const { data: dup } = await supabase
        .from('customers')
        .select('id,name,phone')
        .eq('phone', nextPhone)
        .neq('id', editModal.id)
        .limit(1)
      if (dup?.length) {
        toast.error(`Phone already exists for ${dup[0].name}`)
        return
      }
    }

    const oldValues = {
      name: editModal.name,
      phone: editModal.phone,
      email: editModal.email,
      address: editModal.address,
      credit_limit: editModal.credit_limit
    }
    const newValues = {
      name: editForm.name,
      phone: nextPhone || null,
      email: editForm.email || null,
      address: editForm.address || null,
      credit_limit: nextLimit
    }

    setEditSaving(true)
    const { error } = await supabase.from('customers').update({
      ...newValues,
      updated_by: user?.id || null,
    }).eq('id', editModal.id)
    if (error) { toast.error(error.message); setEditSaving(false); return }
    
    await logActivity(
      user?.id, 
      'EDIT_CUSTOMER', 
      'customer', 
      editModal.id, 
      { name: editForm.name }, // keep short context in details
      oldValues,
      newValues
    )
    toast.success('Customer updated!')
    setEditModal(null); setSelected(null); load(); setEditSaving(false)
  }

  async function deleteCustomer(c) {
    if (parseFloat(c.balance || 0) > 0) {
      toast.error(`Cannot delete — ${c.name} has outstanding balance of ${fmt(c.balance)}`); return
    }
    await supabase.from('customers').update({ is_active: false, updated_by: user?.id || null }).eq('id', c.id)
    await logActivity(user?.id, 'DELETE_CUSTOMER', 'customer', c.id, { name: c.name })
    toast.success(`${c.name} deleted`)
    setSelected(null); load()
  }

  async function openPromoSettings() {
    setLoading(true)
    const { data, error } = await supabase.from('promo_settings').select('*').eq('id', 1).single()
    if (data) setPromoForm(data)
    setPromoModal(true)
    setLoading(false)
  }

  async function savePromoSettings() {
    setPromoSaving(true)
    const payload = { ...promoForm, updated_by: user?.id || null, updated_at: new Date().toISOString() }
    const { error } = await supabase.from('promo_settings').upsert({ id: 1, ...payload })
    if (error) toast.error(error.message)
    else {
      toast.success('Loyalty settings updated!')
      setPromoModal(false)
    }
    setPromoSaving(false)
  }

  const totalOutstanding = customers.reduce((s, c) => s + parseFloat(c.balance || 0), 0)

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Customers" sub={`${customers.length} customers`}
        actions={
          <div style={{ display: 'flex', gap: 10 }}>
            <Btn onClick={openPromoSettings} variant="soft">⚙️ Loyalty Settings</Btn>
            <Btn onClick={() => setCreditOnly(!creditOnly)} variant={creditOnly ? "warning" : "ghost"}>
              {creditOnly ? "Showing Credit Only" : "Filter: Credit Only"}
            </Btn>
            <Btn onClick={() => setAddModal(true)} variant="primary">+ Add Customer</Btn>
          </div>
        }
      />
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 24 }}>
        <Card style={{ padding: '16px 20px' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Total</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--blue)' }}>{customers.length}</div></Card>
        <Card style={{ padding: '16px 20px' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>With Dues</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--amber)' }}>{customers.filter(c => c.balance > 0).length}</div></Card>
        <Card style={{ padding: '16px 20px' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Outstanding</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--red)' }}>{fmt(totalOutstanding)}</div></Card>
      </div>
      <Card>
        <Table loading={loading}
          columns={[
            { key: 'name', label: 'Name', bold: true },
            { key: 'phone', label: 'Phone', dim: true, render: r => r.phone || '—' },
            { key: 'email', label: 'Email', dim: true, render: r => r.email || '—' },
            { key: 'loyalty_points', label: 'Loyalty Pts', right: true, mono: true, render: r => r.loyalty_points ? fmt(r.loyalty_points) : '0' },
            { key: 'credit_limit', label: 'Credit Limit', right: true, mono: true, render: r => fmt(r.credit_limit) },
            {
              key: 'balance', label: 'Outstanding', right: true, render: r => (
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: r.balance > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(r.balance)}</span>
              )
            },
            {
              key: 'util', label: 'Credit Used', render: r => {
                if (!r.credit_limit) return '—'
                const pct = Math.min(100, Math.round((r.balance / r.credit_limit) * 100))
                return (
                  <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                    <div style={{ flex: 1, height: 6, background: 'var(--bg3)', borderRadius: 3, minWidth: 60 }}>
                      <div style={{ width: `${pct}%`, height: '100%', background: pct > 80 ? 'var(--red)' : 'var(--amber)', borderRadius: 3 }} />
                    </div>
                    <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--text3)' }}>{pct}%</span>
                  </div>
                )
              }
            },
          ]}
          rows={creditOnly ? customers.filter(c => c.balance > 0) : customers}
          onRowClick={openCust}
          emptyMsg="No customers"
        />
      </Card>

      {/* Customer detail */}
      <Modal open={!!selected} onClose={() => setSelected(null)} title={selected?.name} width={880}>
        {selected && (
          <div style={{ display: 'grid', gridTemplateColumns: '320px 1fr', gap: 24 }}>
            {/* Left Column: Info & Actions */}
            <div style={{ borderRight: '1px solid var(--border)', paddingRight: 24 }}>
              <ActionBar actions={[
                { icon: '✏️', label: 'Edit', color: 'var(--blue)', onClick: () => { setEditForm({ name: selected.name, phone: selected.phone || '', email: selected.email || '', address: selected.address || '', credit_limit: selected.credit_limit }); setEditModal(selected) } },
                {
                  icon: '🗑', label: 'Delete', color: 'var(--red)', onClick: () => deleteCustomer(selected),
                  disabled: parseFloat(selected.balance || 0) > 0
                },
              ]} />
              <div style={{ display: 'grid', gridTemplateColumns: '1fr', gap: 10, marginBottom: 16 }}>
                {[
                  { l: 'Phone', v: selected.phone || '—' },
                  { l: 'Email', v: selected.email || '—' },
                  { l: 'Address', v: selected.address || '—' },
                  { l: 'Loyalty Points', v: selected.loyalty_points ? fmt(selected.loyalty_points) : '0' },
                  { l: 'Credit Limit', v: fmt(selected.credit_limit) },
                  { l: (selected.balance < 0 ? 'Store Credit' : 'Outstanding'), v: <span style={{ color: selected.balance > 0 ? 'var(--red)' : selected.balance < 0 ? 'var(--green)' : 'inherit', fontWeight: 900 }}>{selected.balance < 0 ? fmt(Math.abs(selected.balance)) : fmt(selected.balance)}</span> },
                ].map(r => (
                  <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                    <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                    <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                  </div>
                ))}
                <div style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>Last Updated By</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>
                    {selected.profiles?.full_name || selected.profiles?.username || 'System / Initial'}
                  </div>
                </div>
              </div>
            </div>

            {/* Right Column: Bill History & Preview */}
            <div style={{ maxHeight: '70vh', overflowY: 'auto', paddingRight: 10 }}>
              <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 14, textTransform: 'uppercase', letterSpacing: 1, display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
                <span>Recent Bills</span>
                <span style={{ fontSize: 11, color: 'var(--text3)' }}>Showing last 10</span>
              </div>
              
              {custBills.map(b => {
                const isPreview = previewingBill === b.id
                return (
                  <div key={b.id} style={{ marginBottom: 12, borderRadius: 12, border: `2px solid ${isPreview ? 'var(--accent)' : 'var(--border)'}`, overflow: 'hidden', background: isPreview ? 'var(--bg3)' : 'transparent', transition: 'all 0.2s' }}>
                    <div 
                      onClick={() => fetchBillItems(b)}
                      style={{ display: 'flex', justifyContent: 'space-between', padding: '12px 16px', fontSize: 14, cursor: 'pointer', alignItems: 'center' }}>
                      <div style={{ display: 'flex', flexDirection: 'column' }}>
                        <span style={{ fontFamily: 'var(--mono)', color: 'var(--accent)', fontWeight: 800 }}>{b.bill_number}</span>
                        <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600 }}>{b.bill_date}</span>
                      </div>
                      <div style={{ textAlign: 'right', display: 'flex', gap: 16, alignItems: 'center' }}>
                        <div style={{ display: 'flex', flexDirection: 'column' }}>
                          <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 15 }}>{fmt(b.total_amount)}</span>
                          <span style={{ fontSize: 10, background: b.status === 'paid' ? 'var(--green-bg)' : 'var(--amber-bg)', color: b.status === 'paid' ? 'var(--green)' : 'var(--amber)', borderRadius: 4, padding: '1px 4px', fontWeight: 800, alignSelf: 'flex-end' }}>{b.status}</span>
                        </div>
                        <span style={{ fontSize: 12, transform: isPreview ? 'rotate(180deg)' : 'none', transition: 'transform 0.2s' }}>▼</span>
                      </div>
                    </div>

                    {isPreview && (
                      <div style={{ padding: '0 16px 16px 16px', borderTop: '1px solid var(--border)' }}>
                        {loadingBill ? (
                          <div style={{ padding: 20, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>Loading items...</div>
                        ) : (
                          <>
                            <div style={{ marginTop: 12 }}>
                              {billItems.map((item, idx) => (
                                <div key={idx} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', fontSize: 13 }}>
                                  <span style={{ fontWeight: 600, color: 'var(--text2)' }}>{item.products?.name} <span style={{ fontSize: 11, color: 'var(--text3)' }}>×{item.qty}</span></span>
                                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 700 }}>{fmt(item.line_total)}</span>
                                </div>
                              ))}
                            </div>
                            <div style={{ marginTop: 10, paddingTop: 10, borderTop: '1px dashed var(--border)', fontSize: 12 }}>
                              <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4 }}>
                                <span style={{ color: 'var(--text3)', fontWeight: 600 }}>Subtotal</span>
                                <span style={{ fontFamily: 'var(--mono)', fontWeight: 700 }}>{fmt(b.subtotal)}</span>
                              </div>
                              {parseFloat(b.discount) > 0 && (
                                <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4, color: 'var(--green)' }}>
                                  <span style={{ fontWeight: 600 }}>Discount / Redemptions</span>
                                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 700 }}>− {fmt(b.discount)}</span>
                                </div>
                              )}
                              {parseFloat(b.points_added) > 0 && (
                                <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4, color: 'var(--blue)' }}>
                                  <span style={{ fontWeight: 600 }}>Points Earned</span>
                                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 700 }}>+ {fmt(b.points_added)}</span>
                                </div>
                              )}
                              <div style={{ marginTop: 8, padding: 8, background: 'var(--bg2)', borderRadius: 8, border: '1px solid var(--border)' }}>
                                <div style={{ fontSize: 10, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 6 }}>Payments</div>
                                {(b.payments || []).map((p, pidx) => (
                                  <div key={pidx} style={{ display: 'flex', justifyContent: 'space-between', fontSize: 11, marginBottom: pidx < b.payments.length - 1 ? 4 : 0 }}>
                                    <span style={{ fontWeight: 700, textTransform: 'uppercase' }}>{p.method}</span>
                                    <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(p.amount)}</span>
                                  </div>
                                ))}
                              </div>
                              <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 10, paddingTop: 6, borderTop: '1px solid var(--border)', fontSize: 15, fontWeight: 900 }}>
                                <span>Total Bill</span>
                                <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(b.total_amount)}</span>
                              </div>
                            </div>
                          </>
                        )}
                      </div>
                    )}
                  </div>
                )
              })}
              {!custBills.length && <div style={{ color: 'var(--text3)', fontWeight: 600, textAlign: 'center', padding: 40, background: 'var(--bg3)', borderRadius: 12 }}>No bills found for this customer</div>}

              {/* D-02: Loyalty Audit Trail */}
              {loyaltyLedger.length > 0 && (
                <div style={{ marginTop: 24 }}>
                  <div
                    onClick={() => setShowLoyalty(v => !v)}
                    style={{ fontWeight: 800, fontSize: 13, color: 'var(--purple)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1, cursor: 'pointer', display: 'flex', alignItems: 'center', justifyContent: 'space-between', padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, border: '1px solid var(--border)' }}>
                    <span>🪙 Loyalty History ({loyaltyLedger.length} events)</span>
                    <span style={{ transform: showLoyalty ? 'rotate(180deg)' : 'none', transition: 'transform 0.2s', fontSize: 10 }}>▼</span>
                  </div>
                  {showLoyalty && (
                    <div style={{ borderRadius: 10, border: '1px solid var(--border)', overflow: 'hidden' }}>
                      {loyaltyLedger.map((e, idx) => {
                        const isPos = parseFloat(e.points_change) > 0
                        const typeColor = { earn: 'var(--green)', redeem: 'var(--blue)', cancel_reversal: 'var(--red)', restore_regrant: 'var(--green)', return_penalty: 'var(--amber)', expire: 'var(--text3)', adjust: 'var(--text2)' }[e.entry_type] || 'var(--text2)'
                        return (
                          <div key={e.id} style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', padding: '9px 14px', borderBottom: idx < loyaltyLedger.length - 1 ? '1px solid var(--border)' : 'none', background: idx % 2 === 0 ? 'transparent' : 'var(--bg3)' }}>
                            <div style={{ flex: 1 }}>
                              <div style={{ fontSize: 11, fontWeight: 800, color: typeColor, textTransform: 'uppercase', letterSpacing: 0.5 }}>{e.entry_type.replace(/_/g, ' ')}</div>
                              <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600 }}>{e.notes || e.bills?.bill_number || ''}</div>
                            </div>
                            <div style={{ textAlign: 'right', marginLeft: 12 }}>
                              <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 13, color: isPos ? 'var(--green)' : 'var(--red)' }}>
                                {isPos ? '+' : ''}{parseFloat(e.points_change).toFixed(2)} pts
                              </div>
                              <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 600 }}>bal: {parseFloat(e.balance_after).toFixed(2)}</div>
                            </div>
                          </div>
                        )
                      })}
                    </div>
                  )}
                </div>
              )}
            </div>
          </div>
        )}
      </Modal>

      {/* Edit Customer modal */}
      <Modal open={!!editModal} onClose={() => setEditModal(null)} title={`Edit — ${editModal?.name}`} width={420}>
        {editModal && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
            <Input label="Name *" value={editForm.name} onChange={e => setEditForm(f => ({ ...f, name: e.target.value }))} autoFocus />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
              <Input label="Phone" value={editForm.phone} onChange={e => setEditForm(f => ({ ...f, phone: e.target.value }))} />
              <Input label="Email" value={editForm.email} onChange={e => setEditForm(f => ({ ...f, email: e.target.value }))} />
            </div>
            <Input label="Address" value={editForm.address} onChange={e => setEditForm(f => ({ ...f, address: e.target.value }))} />
            <Input label="Credit Limit ₹" type="number" min={0} value={editForm.credit_limit} onChange={e => setEditForm(f => ({ ...f, credit_limit: e.target.value }))} />
            <Btn onClick={saveEdit} variant="primary" size="lg" style={{ width: '100%' }} loading={editSaving}>Save Changes</Btn>
          </div>
        )}
      </Modal>

      {/* Add Customer modal */}
      <Modal open={addModal} onClose={() => setAddModal(false)} title="Add Customer" width={420}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <Input label="Name *" value={form.name} onChange={e => setForm(f => ({ ...f, name: e.target.value }))} autoFocus />
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Input label="Phone" value={form.phone} onChange={e => setForm(f => ({ ...f, phone: e.target.value }))} />
            <Input label="Email" value={form.email} onChange={e => setForm(f => ({ ...f, email: e.target.value }))} />
          </div>
          <Input label="Address" value={form.address} onChange={e => setForm(f => ({ ...f, address: e.target.value }))} />
          <Input label="Credit Limit ₹" type="number" min={0} value={form.credit_limit} onChange={e => setForm(f => ({ ...f, credit_limit: e.target.value }))} />
          <Btn onClick={addCustomer} variant="primary" size="lg" style={{ width: '100%' }} loading={saving}>Add Customer</Btn>
        </div>
      </Modal>

      {/* Promo Settings Modal */}
      <Modal open={promoModal} onClose={() => setPromoModal(false)} title="Loyalty Program Settings" width={480}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          <div style={{ display: 'flex', gap: 10, alignItems: 'center', background: 'var(--bg3)', padding: '12px 16px', borderRadius: 10 }}>
            <input type="checkbox" id="promo-active" checked={promoForm.is_active} onChange={e => setPromoForm(f => ({ ...f, is_active: e.target.checked }))} style={{ width: 18, height: 18, accentColor: 'var(--accent)', cursor: 'pointer' }} />
            <label htmlFor="promo-active" style={{ fontSize: 14, fontWeight: 800, cursor: 'pointer' }}>Enable Loyalty Program</label>
          </div>

          <div style={{ opacity: promoForm.is_active ? 1 : 0.5, pointerEvents: promoForm.is_active ? 'auto' : 'none', display: 'flex', flexDirection: 'column', gap: 14, transition: 'opacity 0.2s' }}>
            <Card style={{ padding: 16, background: 'var(--blue-bg)', border: '1px solid rgba(59, 130, 246, 0.2)' }}>
              <div style={{ fontSize: 12, fontWeight: 700, color: 'var(--blue)', marginBottom: 4 }}>Information</div>
              <div style={{ fontSize: 13, color: 'var(--blue)', opacity: 0.9, lineHeight: 1.4 }}>
                These values determine how customers earn discounts or points based on their eligible monthly purchases (excluding items marked "Discount Ineligible").
              </div>
            </Card>

            <Input label="Monthly Spend Threshold ₹" type="number" min={0} value={promoForm.threshold_amount} onChange={e => setPromoForm(f => ({ ...f, threshold_amount: e.target.value }))} />
            <Input label="Reward Percentage %" type="number" min={0} max={100} value={promoForm.discount_percent} onChange={e => setPromoForm(f => ({ ...f, discount_percent: e.target.value }))} />
            <Input label="Points Expiry (Days)" type="number" min={1} value={promoForm.points_expiry_days} onChange={e => setPromoForm(f => ({ ...f, points_expiry_days: e.target.value }))} />
            
            <Card style={{ padding: 16, background: 'var(--bg3)', marginTop: 8 }}>
              <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 8, letterSpacing: 0.5 }}>Hardware Settings</div>
              <Input 
                label="Thermal Printer Name (Windows)" 
                placeholder="e.g. recieptprinter" 
                value={promoForm.thermal_printer_name || ''} 
                onChange={e => setPromoForm(f => ({ ...f, thermal_printer_name: e.target.value }))} 
                help="Type the exact name from Windows Printers & Scanners (e.g. recieptprinter)"
              />
            </Card>
          </div>

          <Btn onClick={savePromoSettings} variant="primary" size="lg" style={{ width: '100%', marginTop: 8 }} loading={promoSaving}>Save Settings</Btn>
        </div>
      </Modal>
    </div>
  )
}

// ── CREDIT ────────────────────────────────────────────────────
export function Credit() {
  const { user } = useAuth()
  const [customers, setCustomers] = useState([])
  const [ledger, setLedger] = useState([])
  const [loading, setLoading] = useState(true)
  const [amount, setAmount] = useState('')
  const [notes, setNotes] = useState('')
  const [saving, setSaving] = useState(false)
  const [custBills, setCustBills] = useState([])
  const [selectedCust, setSelectedCust] = useState(null)
  const [payModal, setPayModal] = useState(null)
  const [payType, setPayType] = useState('cash')
  const [refNum, setRefNum] = useState('')
  const [confirmClear, setConfirmClear] = useState(null)
  const [clearPayType, setClearPayType] = useState('cash')
  const [clearRef, setClearRef] = useState('')
  const [search, setSearch] = useState('')
  const [dateFrom, setDateFrom] = useState(() => {
    const d = new Date(); d.setDate(d.getDate() - 30)
    return d.toISOString().split('T')[0]
  })
  const [dateTo, setDateTo] = useState(() => new Date().toISOString().split('T')[0])

  useEffect(() => { load() }, [dateFrom, dateTo])

  async function load() {
    setLoading(true)
    const [c, l] = await Promise.all([
      supabase.from('customers').select('*').neq('id', 1).gt('credit_limit', 0).order('name'),
      supabase.from('credit_ledger').select('*, customers(name)')
        .gte('created_at', `${dateFrom}T00:00:00Z`)
        .lte('created_at', `${dateTo}T23:59:59Z`)
        .order('created_at', { ascending: false })
    ])
    setCustomers(c.data || [])
    setLedger(l.data || [])
    setLoading(false)
  }

  async function openCust(c) {
    if (selectedCust?.id === c.id) {
      // Toggle off
      setSelectedCust(null)
      setCustBills([])
      return
    }
    const { data: cust } = await supabase.from('customers').select('*').eq('id', c.id).single()
    setSelectedCust(cust || c)
    const { data } = await supabase.from('bills')
      // N-06 FIX: include payments(method,amount) so clearBill can compute credit portion
      .select('id,bill_number,bill_date,total_amount,status,payments(method,amount)')
      .eq('customer_id', c.id)
      .eq('status', 'unpaid')
      .order('created_at', { ascending: false })
    setCustBills(data || [])
  }

  async function clearBill(bill) {
    setSaving(true)
    try {
      const { data: result, error } = await supabase.rpc('clear_credit_bill', {
        p_bill_id:     bill.id,
        p_pay_type:    clearPayType,
        p_reference:   clearRef || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // N-06 FIX: log only the credit portion to cash counter, not the full total_amount
      // (split bills: e.g. ₹400 cash + ₹600 credit — only ₹600 is collected now)
      if (clearPayType === 'cash') {
        try {
          const creditPortion = bill.payments
            ?.filter(p => p.method === 'credit')
            .reduce((s, p) => s + parseFloat(p.amount || 0), 0) || parseFloat(bill.total_amount)
          await logCashMovement({
            amount:        parseFloat(creditPortion.toFixed(2)),
            direction:     'in',
            sourceType:    'credit_bill_clear',
            sourceId:      bill.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     bill.bill_number,
            meta: {
              bill_number:  bill.bill_number,
              customer_id:  selectedCust.id,
              customer_name: selectedCust.name,
              credit_portion: parseFloat(creditPortion.toFixed(2)),
              total_amount: parseFloat(bill.total_amount),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Bill ${bill.bill_number} cleared!`)
      setConfirmClear(null); setClearPayType('cash'); setClearRef('')
      await openCust(selectedCust); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  async function recordPayment() {
    const amt = parseFloat(amount)
    if (!amt || amt <= 0) { toast.error('Enter valid amount'); return }
    if (amt > payModal.balance) { toast.error('Amount exceeds outstanding balance'); return }
    setSaving(true)
    try {
      const { data: result, error } = await supabase.rpc('record_credit_payment', {
        p_customer_id: payModal.id,
        p_amount:      amt,
        p_pay_type:    payType,
        p_notes:       notes || null,
        p_reference:   refNum || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Cash counter log — best-effort.
      if (payType === 'cash') {
        try {
          await logCashMovement({
            amount:        parseFloat(amt.toFixed(2)),
            direction:     'in',
            sourceType:    'credit_direct_payment',
            sourceId:      payModal.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              customer_id:   payModal.id,
              customer_name: payModal.name,
              amount:        parseFloat(amt.toFixed(2)),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Payment of ${fmt(amt)} recorded!`)
      setPayModal(null); setAmount(''); setNotes(''); setRefNum(''); setPayType('cash')
      load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  async function cancelCreditEntry(entry) {
    if (entry.notes?.includes('[REVERSED]')) { toast.error('Already reversed'); return }
    if (!window.confirm(`Reverse this ${entry.entry_type} of ${fmt(entry.amount)}?`)) return
    setSaving(true)
    try {
      const { error } = await supabase.rpc('reverse_credit_entry', {
        p_entry_id:    entry.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error
      toast.success('Entry reversed')
      load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  // Filter ledger down if a customer is selected
  const displayLedger = selectedCust
    ? ledger.filter(e => e.customer_id === selectedCust.id)
    : ledger;

  // Derived stats for the *displayed* ledger
  const moneyOut = displayLedger.filter(e => e.entry_type === 'debit').reduce((s, e) => s + parseFloat(e.amount), 0)
  const moneyIn = displayLedger.filter(e => e.entry_type === 'credit').reduce((s, e) => s + parseFloat(e.amount), 0)

  const filteredCustomers = customers.filter(c =>
    c.name.toLowerCase().includes(search.toLowerCase()) ||
    (c.phone && c.phone.includes(search))
  )

  const totalOutstanding = customers.reduce((s, c) => s + parseFloat(c.balance || 0), 0)

  return (
    <div className="fade-up" style={{ display: 'flex', height: 'calc(100vh - 64px)', overflow: 'hidden' }}>
      {/* LEFT RAIL: Searchable Customer List */}
      <div style={{ width: 320, background: 'var(--bg2)', borderRight: '2px solid var(--border)', display: 'flex', flexDirection: 'column', flexShrink: 0 }}>
        <div style={{ padding: '24px 20px 16px', borderBottom: '1px solid var(--border)' }}>
          <div style={{ fontSize: 18, fontWeight: 900, marginBottom: 16, color: 'var(--ink)' }}>Credit Customers</div>
          <div style={{ position: 'relative' }}>
            <span style={{ position: 'absolute', left: 12, top: '50%', transform: 'translateY(-50%)', opacity: 0.5 }}>🔍</span>
            <input
              value={search}
              onChange={e => setSearch(e.target.value)}
              placeholder="Search customers..."
              style={{ width: '100%', padding: '10px 12px 10px 34px', background: 'var(--bg)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13, fontWeight: 600, outline: 'none', color: 'var(--ink)' }}
            />
          </div>
        </div>
        <div style={{ flex: 1, overflowY: 'auto', padding: '10px 8px' }}>
          {filteredCustomers.map(c => (
            <div key={c.id}
              onClick={() => openCust(c)}
              style={{
                padding: '12px 14px', borderRadius: 10, cursor: 'pointer', marginBottom: 4,
                background: selectedCust?.id === c.id ? 'var(--bg3)' : 'transparent',
                border: `1.5px solid ${selectedCust?.id === c.id ? 'var(--border)' : 'transparent'}`,
                transition: 'all 0.12s'
              }}
              onMouseEnter={e => { if (selectedCust?.id !== c.id) e.currentTarget.style.background = 'var(--bg3)' }}
              onMouseLeave={e => { if (selectedCust?.id !== c.id) e.currentTarget.style.background = 'transparent' }}
            >
              <div style={{ fontWeight: 800, fontSize: 14, color: 'var(--ink)', marginBottom: 2 }}>{c.name}</div>
              <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600 }}>{c.phone || 'No phone'}</span>
                <span style={{ fontFamily: 'var(--mono)', fontSize: 13, fontWeight: 900, color: c.balance > 0 ? 'var(--red)' : 'var(--green)' }}>
                  {fmt(c.balance)}
                </span>
              </div>
            </div>
          ))}
          {loading && <div style={{ padding: 20, textAlign: 'center' }}><Spinner /></div>}
        </div>
      </div>

      {/* MAIN AREA: Ledger & Details */}
      <div style={{ flex: 1, display: 'flex', flexDirection: 'column', overflow: 'hidden', background: 'var(--bg)' }}>
        <div style={{ padding: '24px 32px', borderBottom: '1px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start', background: 'var(--bg2)' }}>
          <div>
            <h1 style={{ fontSize: 22, fontWeight: 900, margin: 0, color: 'var(--ink)' }}>
              {selectedCust ? `${selectedCust.name}'s Ledger Activity` : 'All Ledger Activity'}
            </h1>
            <p style={{ margin: '4px 0 16px', fontSize: 13, color: 'var(--text3)', fontWeight: 600 }}>Review transactions and payments</p>
            {/* Summary Cards moved to top section */}
            <div style={{ display: 'flex', gap: 12 }}>
              <div style={{ background: 'var(--bg)', padding: '10px 14px', borderRadius: 10, borderLeft: '4px solid var(--amber)', borderTop: '1px solid var(--border)', borderRight: '1px solid var(--border)', borderBottom: '1px solid var(--border)' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>- Dues</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--amber)' }}>{fmt(moneyOut)}</div>
              </div>
              <div style={{ background: 'var(--bg)', padding: '10px 14px', borderRadius: 10, borderLeft: '4px solid var(--green)', borderTop: '1px solid var(--border)', borderRight: '1px solid var(--border)', borderBottom: '1px solid var(--border)' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>+ Paid</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--green)' }}>{fmt(moneyIn)}</div>
              </div>
              <div style={{ background: 'var(--bg)', padding: '10px 14px', borderRadius: 10, borderLeft: `4px solid ${moneyOut - moneyIn >= 0 ? 'var(--blue)' : 'var(--green)'}`, borderTop: '1px solid var(--border)', borderRight: '1px solid var(--border)', borderBottom: '1px solid var(--border)' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 4 }}>Net Flow</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: moneyIn - moneyOut >= 0 ? 'var(--green)' : 'var(--red)' }}>
                  {moneyIn - moneyOut >= 0 ? '+' : '-'} {fmt(Math.abs(moneyIn - moneyOut))}
                </div>
              </div>
            </div>
          </div>
          <div style={{ display: 'flex', gap: 12, alignItems: 'center' }}>
            <div style={{ display: 'flex', alignItems: 'center', gap: 8, background: 'var(--bg)', padding: '6px 12px', borderRadius: 10, border: '2px solid var(--border)' }}>
              <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)' }}>FROM</span>
              <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)} style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 700, outline: 'none', color: 'var(--ink)' }} />
              <span style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', marginLeft: 4 }}>TO</span>
              <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)} style={{ border: 'none', background: 'none', fontSize: 13, fontWeight: 700, outline: 'none', color: 'var(--ink)' }} />
            </div>
          </div>
        </div>

        <div style={{ flex: 1, overflowY: 'auto', padding: '24px 32px' }}>
          <Card style={{ marginBottom: 32 }}>
            <div style={{ padding: '16px 20px', borderBottom: '2px solid var(--border)', fontWeight: 800, fontSize: 15, display: 'flex', justifyContent: 'space-between' }}>
              <span>Recent Filtered Entries</span>
              <span style={{ color: 'var(--text3)', fontSize: 12 }}>{displayLedger.length} records</span>
            </div>
            <Table
              columns={[
                { key: 'created_at', label: 'Date', dim: true, render: r => new Date(r.created_at).toLocaleDateString('en-IN'), nowrap: true },
                { key: 'customer', label: 'Customer', render: r => r.customers?.name },
                {
                  key: 'type', label: 'Type', render: r => (
                    <span style={{
                      background: r.entry_type === 'debit' ? 'var(--amber-bg)' : 'var(--green-bg)',
                      color: r.entry_type === 'debit' ? 'var(--amber)' : 'var(--green)',
                      borderRadius: 20, padding: '3px 10px', fontSize: 11, fontWeight: 800, textTransform: 'uppercase'
                    }}>
                      {r.entry_type === 'debit' ? '↑ Due' : '↓ Pay'}
                    </span>
                  )
                },
                {
                  key: 'amount', label: 'Amount', right: true, mono: true, bold: true, render: r => (
                    <span style={{ color: r.entry_type === 'debit' ? 'var(--amber)' : 'var(--green)' }}>
                      {r.entry_type === 'debit' ? '-' : '+'} {fmt(r.amount)}
                    </span>
                  )
                },
                { key: 'balance', label: 'Balance After', right: true, mono: true, render: r => <span style={{ color: r.balance_after > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(r.balance_after)}</span> },
                {
                  key: 'notes', label: 'Notes', dim: true, render: r => (
                    <span style={{ color: r.notes?.includes('[CANCELLED]') ? 'var(--red)' : r.notes?.includes('[REVERSED]') ? 'var(--blue)' : 'inherit', fontWeight: r.notes?.includes('[') ? 700 : 400 }}>
                      {r.notes}
                    </span>
                  )
                },
                {
                  key: 'actions', label: '', render: r => (
                    !r.notes?.includes('[') && <Btn size="sm" variant="ghost" onClick={() => cancelCreditEntry(r)}>✕</Btn>
                  )
                }
              ]}
              rows={displayLedger}
              emptyMsg={selectedCust ? "No entries found for this customer and period" : "No entries found for this period"}
            />
          </Card>

          {/* Quick Actions / Active Customer View */}
          {selectedCust && (
            <div className="slide-in" style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
              <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start' }}>
                <div>
                  <div style={{ fontWeight: 900, fontSize: 18, color: 'var(--ink)' }}>{selectedCust.name} — Unpaid Bills</div>
                  <div style={{ fontSize: 13, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>Review and clear outstanding invoices</div>
                </div>
                <div style={{ display: 'flex', gap: 10 }}>
                  <Card style={{ padding: '10px 16px', background: 'var(--bg3)', minWidth: 150 }}>
                    <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', marginBottom: 4 }}>Current Balance</div>
                    <div style={{ fontSize: 20, fontWeight: 900, color: selectedCust.balance > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(selectedCust.balance)}</div>
                  </Card>
                  <Card style={{ padding: '10px 16px', background: 'var(--bg3)', minWidth: 150 }}>
                    <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', marginBottom: 4 }}>Credit Limit</div>
                    <div style={{ fontSize: 16, fontWeight: 700, marginTop: 4 }}>{fmt(selectedCust.credit_limit)}</div>
                  </Card>
                  <Btn variant="success" size="lg" onClick={() => setPayModal(selectedCust)} style={{ alignSelf: 'stretch' }}>Record Direct Payment</Btn>
                </div>
              </div>

              <Card>
                <Table
                  columns={[
                    { key: 'bill_number', label: 'Bill No.', mono: true, bold: true },
                    { key: 'bill_date', label: 'Date', dim: true },
                    { key: 'total', label: 'Bill Total', right: true, mono: true, dim: true, render: r => fmt(r.total_amount) },
                    { key: 'credit', label: 'Credit Due', right: true, mono: true, bold: true, render: r => {
                      const cp = r.payments?.filter(p => p.method === 'credit').reduce((s, p) => s + parseFloat(p.amount || 0), 0) || parseFloat(r.total_amount)
                      return <span style={{ color: 'var(--amber)' }}>{fmt(cp)}</span>
                    }},
                    {
                      key: 'actions', label: '', render: r => (
                        <Btn size="sm" variant="success" loading={saving} onClick={() => setConfirmClear(r)}>Mark Paid</Btn>
                      )
                    }
                  ]}
                  rows={custBills}
                  emptyMsg="No unpaid bills for this customer"
                />
              </Card>
            </div>
          )}
        </div>
      </div>

      {/* Shared Modals */}
      <Modal open={!!payModal} onClose={() => { setPayModal(null); setAmount(''); setNotes(''); setRefNum(''); setPayType('cash') }} title={`Payment — ${payModal?.name}`} width={460}>
        {payModal && (
          <div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: '14px 18px', marginBottom: 20, display: 'flex', justifyContent: 'space-between' }}>
              <span style={{ color: 'var(--text2)', fontWeight: 700 }}>Outstanding</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: 'var(--red)' }}>{fmt(payModal.balance)}</span>
            </div>
            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Select Method</div>
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 8, marginBottom: 16 }}>
              {[{ id: 'cash', icon: '💵', label: 'Cash' }, { id: 'upi', icon: '📱', label: 'UPI' }, { id: 'bank', icon: '🏦', label: 'Bank' }, { id: 'cheque', icon: '🎫', label: 'Cheque' }].map(m => (
                <button key={m.id} onClick={() => setPayType(m.id)} style={{
                  padding: '10px 5px', borderRadius: 10, cursor: 'pointer', border: `2px solid ${payType === m.id ? 'var(--green)' : 'var(--border)'}`,
                  background: payType === m.id ? 'var(--green-bg)' : 'var(--bg)', display: 'flex', flexDirection: 'column', alignItems: 'center', gap: 4,
                  fontFamily: 'var(--font)', transition: 'all 0.1s',
                }}>
                  <span style={{ fontSize: 18 }}>{m.icon}</span>
                  <span style={{ fontSize: 11, fontWeight: 700, color: payType === m.id ? 'var(--green)' : 'var(--text2)' }}>{m.label}</span>
                </button>
              ))}
            </div>
            <Input label="Amount Received ₹" type="number" min={1} value={amount} onChange={e => setAmount(e.target.value)} style={{ marginBottom: 12 }} autoFocus />
            {(payType === 'bank' || payType === 'upi' || payType === 'cheque') && (
              <Input label={payType === 'cheque' ? "Cheque Number" : "Transaction ID / Ref"} value={refNum} onChange={e => setRefNum(e.target.value)} style={{ marginBottom: 12 }} />
            )}
            <Input label="Internal Notes (Optional)" value={notes} onChange={e => setNotes(e.target.value)} placeholder="e.g. Cleared by manager" style={{ marginBottom: 20 }} />
            <Btn onClick={recordPayment} variant="success" size="lg" style={{ width: '100%' }} loading={saving}>✓ Record Payment</Btn>
          </div>
        )}
      </Modal>

      {confirmClear && (
        <Modal open={!!confirmClear} onClose={() => setConfirmClear(null)} title="Clear Bill" width={400}>
          <div style={{ textAlign: 'center' }}>
            <div style={{ fontSize: 40, marginBottom: 10 }}>🧾</div>
            <div style={{ fontWeight: 800, fontSize: 18, marginBottom: 4 }}>Mark Paid?</div>
            <div style={{ color: 'var(--text2)', marginBottom: 20 }}>
              Confirm payment for Bill {confirmClear.bill_number}<br/>
              {(() => {
                const cp = confirmClear.payments?.filter(p => p.method === 'credit').reduce((s, p) => s + parseFloat(p.amount || 0), 0)
                const isSplit = cp && cp < parseFloat(confirmClear.total_amount)
                return isSplit
                  ? <><strong style={{ color: 'var(--amber)' }}>Credit due: {fmt(cp)}</strong> <span style={{ fontSize: 12 }}>(of {fmt(confirmClear.total_amount)} total — {fmt(parseFloat(confirmClear.total_amount) - cp)} already paid in cash/UPI)</span></>
                  : <strong>{fmt(confirmClear.total_amount)}</strong>
              })()}
            </div>
            <div style={{ marginBottom: 16, textAlign: 'left' }}>
              <div style={{ fontWeight: 800, fontSize: 12, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 8 }}>Payment Method</div>
              <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 6 }}>
                {[{ id: 'cash', label: 'Cash' }, { id: 'upi', label: 'UPI' }, { id: 'bank', label: 'Bank' }, { id: 'cheque', label: 'Cheque' }].map(m => (
                  <button key={m.id} onClick={() => setClearPayType(m.id)} style={{
                    padding: '8px 4px', borderRadius: 8, border: `2px solid ${clearPayType === m.id ? 'var(--green)' : 'var(--border)'}`,
                    background: clearPayType === m.id ? 'var(--green-bg)' : 'var(--bg)', cursor: 'pointer', fontWeight: 700, fontSize: 11,
                  }}>{m.label}</button>
                ))}
              </div>
              {clearPayType !== 'cash' && (
                <div style={{ marginTop: 10 }}>
                  <Input label="Reference" value={clearRef} onChange={e => setClearRef(e.target.value)} placeholder="UTR / cheque / tx id" />
                </div>
              )}
            </div>
            <div style={{ display: 'flex', gap: 10, justifyContent: 'center' }}>
              <Btn variant="soft" onClick={() => setConfirmClear(null)}>Cancel</Btn>
              <Btn variant="success" onClick={() => clearBill(confirmClear)} loading={saving}>Yes, Confirm</Btn>
            </div>
          </div>
        </Modal>
      )}
    </div>
  )
}

// ── REPORTS ────────────────────────────────────────────────────
export function Reports() {
  const { user } = useAuth()
  const [sales, setSales] = useState([])
  const [loading, setLoading] = useState(true)
  const [tab, setTab] = useState('balance') // 'balance' | 'sales' | 'purchases'
  const [discountBills, setDiscountBills] = useState([])
  const [discountAuditRows, setDiscountAuditRows] = useState([])
  const [billStatusMap, setBillStatusMap] = useState({})
  const [discountPreview, setDiscountPreview] = useState(null)

  // Purchase analytics state
  const [pos, setPOs] = useState([])
  const [allPos, setAllPos] = useState([])   // all-time, for balance sheet
  const [suppliers, setSuppliers] = useState([])
  const [customers, setCustomers] = useState([])
  const [billItems, setBillItems] = useState([])   // for cost-based profit
  const [purchaseLoading, setPurchaseLoading] = useState(true)
  const [dateFrom, setDateFrom] = useState(() => {
    const d = new Date(); d.setMonth(d.getMonth() - 3)
    return d.toISOString().split('T')[0]
  })
  const [dateTo, setDateTo] = useState(() => new Date().toISOString().split('T')[0])

  useEffect(() => {
    supabase.from('v_daily_sales').select('*').limit(365)
      .then(({ data }) => { setSales((data || []).reverse()); setLoading(false) })
    // All-time received POs for balance sheet — don't select payment_status (column may not exist)
    supabase.from('purchase_orders')
      .select('total_amount, suppliers(name), purchase_order_items(line_total, qty_ordered, products(name,brand,base_unit))')
      .eq('status', 'received')
      .then(({ data, error }) => { if (!error) setAllPos(data || []) })
    supabase.from('suppliers').select('id,name,balance').eq('is_active', true)
      .then(({ data }) => setSuppliers(data || []))
    supabase.from('customers').select('id,name,balance,credit_limit').neq('id', 1).eq('is_active', true)
      .then(({ data }) => setCustomers(data || []))
    // Bill items with product cost prices for actual margin calculation
    supabase.from('bill_items')
      .select('qty, base_units, unit_price, line_total, products(name, brand, base_price, cost_price)')
      .then(({ data }) => setBillItems(data || []))

    supabase.from('bills')
      .select('id,bill_number,bill_date,customer_id,total_amount,discount,points_used,customers(name),creator:profiles!bills_created_by_fkey(username,full_name),updater:profiles!bills_updated_by_fkey(username,full_name)')
      .gt('discount', 0)
      .neq('status', 'cancelled')
      .order('created_at', { ascending: false })
      .limit(500)
      .then(({ data }) => setDiscountBills(data || []))

    supabase.from('activity_log')
      .select('id,created_at,entity_id,details,actor:profiles!activity_log_user_id_fkey(username,full_name)')
      .eq('entity_type', 'bill')
      .in('action', ['CREATE_BILL_DISCOUNT', 'EDIT_BILL_DISCOUNT', 'RESTORE_BILL_DISCOUNT', 'CANCEL_BILL_DISCOUNT'])
      .order('created_at', { ascending: false })
      .limit(1200)
      .then(({ data }) => {
        const rows = (data || []).map(r => {
          const d = typeof r.details === 'string' ? (() => { try { return JSON.parse(r.details) } catch (_) { return {} } })() : (r.details || {})
          return {
            id: r.id,
            billId: r.entity_id,
            created_at: r.created_at,
            bill_number: d.bill_number || `#${r.entity_id}`,
            customer_name: d.customer_name || 'Walk-in',
            manualDiscount: parseFloat(d.manual_discount || 0),
            loyaltyDiscount: parseFloat(d.loyalty_discount || 0),
            pointsUsed: parseFloat(d.loyalty_points_redeemed || 0),
            totalDiscount: parseFloat(d.total_discount || 0),
            operatorName: r.actor?.full_name || r.actor?.username || 'System',
          }
        })
        setDiscountAuditRows(rows)
      })

    supabase.from('bills')
      .select('id,status')
      .order('created_at', { ascending: false })
      .limit(3000)
      .then(({ data }) => {
        const map = (data || []).reduce((acc, b) => {
          acc[b.id] = b.status || 'paid'
          return acc
        }, {})
        setBillStatusMap(map)
      })
  }, [])

  useEffect(() => {
    setPurchaseLoading(true)
    supabase.from('purchase_orders')
      .select('id, po_number, total_amount, order_date, received_date, status, suppliers(name), purchase_order_items(*, products(name,brand,base_unit))')
      .eq('status', 'received')
      .then(({ data, error }) => {
        // Filter by date client-side to avoid issues with null received_date
        const all = data || []
        const filtered = all.filter(p => {
          const d = p.received_date || p.order_date || ''
          return d >= dateFrom && d <= dateTo
        })
        setPOs(filtered)
        setPurchaseLoading(false)
      })
  }, [dateFrom, dateTo])

  // ── Sales aggregations ──
  const totalRevenue = sales.reduce((s, r) => s + parseFloat(r.total_revenue || 0), 0)
  const totalBills = sales.reduce((s, r) => s + parseInt(r.bill_count || 0), 0)
  const avgBill = totalBills ? totalRevenue / totalBills : 0
  const cashTotal = sales.reduce((s, r) => s + parseFloat(r.cash || 0), 0)
  const upiTotal = sales.reduce((s, r) => s + parseFloat(r.upi || 0), 0)
  const creditTotal = sales.reduce((s, r) => s + parseFloat(r.credit || 0), 0)
  const payPie = [{ name: 'Cash', value: cashTotal }, { name: 'UPI', value: upiTotal }, { name: 'Credit', value: creditTotal }].filter(d => d.value > 0)
  const COLORS = ['var(--green)', 'var(--blue)', 'var(--amber)']
  const chartData = sales.map(r => ({
    label: new Date(r.bill_date).toLocaleDateString('en-IN', { day: '2-digit', month: 'short' }),
    revenue: parseFloat(r.total_revenue || 0),
  }))

  const discountRows = discountBills.map(b => {
    const pointsUsed = parseFloat(b.points_used || 0)
    const totalDiscount = parseFloat(b.discount || 0)
    const manualDiscount = Math.max(0, totalDiscount - pointsUsed)
    return {
      ...b,
      pointsUsed,
      totalDiscount,
      manualDiscount,
      operatorName: b.updater?.full_name || b.updater?.username || b.creator?.full_name || b.creator?.username || 'System',
    }
  }).filter(r => r.manualDiscount > 0)

  const latestDiscountByBill = Object.values(
    discountAuditRows.reduce((acc, r) => {
      const key = String(r.billId || '')
      if (!key) return acc
      if (!acc[key] || new Date(r.created_at) > new Date(acc[key].created_at)) {
        acc[key] = r
      }
      return acc
    }, {})
  )

  const detailedDiscountRows = latestDiscountByBill
    .filter(r => (billStatusMap[r.billId] || 'paid') !== 'cancelled')
    .map(r => ({
      ...r,
      bill_date: new Date(r.created_at).toISOString().split('T')[0],
    }))
    .filter(r => (r.manualDiscount + r.loyaltyDiscount + r.pointsUsed) > 0)

  const discountLedger = detailedDiscountRows.length
    ? detailedDiscountRows
    : discountRows.map(r => ({
      billId: r.id,
      bill_number: r.bill_number,
      bill_date: r.bill_date,
      customer_name: r.customers?.name || 'Walk-in',
      manualDiscount: r.manualDiscount,
      loyaltyDiscount: 0,
      pointsUsed: r.pointsUsed,
      totalDiscount: r.totalDiscount,
      operatorName: r.operatorName,
    }))

  const manualLossTotal = discountLedger.reduce((s, r) => s + parseFloat(r.manualDiscount || 0), 0)
  const loyaltyDiscTotal = discountLedger.reduce((s, r) => s + parseFloat(r.loyaltyDiscount || 0), 0)
  const loyaltyPointsTotal = discountLedger.reduce((s, r) => s + parseFloat(r.pointsUsed || 0), 0)
  const allDiscountLoss = manualLossTotal + loyaltyDiscTotal + loyaltyPointsTotal

  const manualByUser = Object.values(discountLedger.reduce((acc, r) => {
    const key = r.operatorName || 'System'
    acc[key] = acc[key] || { operatorName: key, manualDiscount: 0, bills: 0 }
    acc[key].manualDiscount += parseFloat(r.manualDiscount || 0)
    if (parseFloat(r.manualDiscount || 0) > 0) acc[key].bills += 1
    return acc
  }, {})).sort((a, b) => b.manualDiscount - a.manualDiscount)

  async function previewBillById(billId) {
    const { data: bill } = await supabase
      .from('bills')
      .select('*, bill_items(*, products(name))')
      .eq('id', billId)
      .single()
    if (!bill) return
    setDiscountPreview({
      ...bill,
      items: (bill.bill_items || []).map(bi => ({
        name: bi.products?.name || 'Unknown',
        qty: bi.qty,
        unit: bi.sale_unit,
        total: bi.line_total,
      })),
    })
  }

  // ── Balance sheet aggregations (all-time) ──
  const totalPurchaseSpend = allPos.reduce((s, p) => s + parseFloat(p.total_amount || 0), 0)

  // Cost-based profit: use current cost_price * base_units per bill item
  // This correctly reflects profit at time of sale using latest received cost
  const costBasedCOGS = billItems.reduce((s, i) => {
    const costPerBase = parseFloat(i.products?.cost_price || 0)
    const baseUnits = parseFloat(i.base_units || 0)
    return s + costPerBase * baseUnits
  }, 0)
  const grossProfit = totalRevenue - costBasedCOGS
  const grossMarginPct = totalRevenue > 0 ? ((grossProfit / totalRevenue) * 100).toFixed(1) : '0.0'
  const totalSupplierOwed = suppliers.reduce((s, x) => s + parseFloat(x.balance || 0), 0)
  const totalCustomerCredit = customers.reduce((s, x) => s + parseFloat(x.balance || 0), 0)
  const netPosition = grossProfit - totalSupplierOwed + totalCustomerCredit

  // Per-product margin (sell price vs cost price)
  const productMargins = Object.values(
    billItems.reduce((acc, i) => {
      const name = i.products?.name || 'Unknown'
      const brand = i.products?.brand || ''
      const sell = parseFloat(i.products?.base_price || 0)
      const cost = parseFloat(i.products?.cost_price || 0)
      if (!acc[name]) acc[name] = { name, brand, sell, cost, revenue: 0, cogs: 0, qty: 0 }
      acc[name].revenue += parseFloat(i.line_total || 0)
      acc[name].cogs += cost * parseFloat(i.base_units || 0)
      acc[name].qty += parseFloat(i.qty || 0)
      return acc
    }, {})
  ).map(p => ({ ...p, profit: p.revenue - p.cogs, margin: p.revenue > 0 ? ((p.revenue - p.cogs) / p.revenue * 100).toFixed(1) : '0.0' }))
    .sort((a, b) => b.profit - a.profit)

  // All-time by supplier
  const bsSupplier = Object.values(
    allPos.reduce((acc, p) => {
      const name = p.suppliers?.name || 'Unknown'
      acc[name] = acc[name] || { name, total: 0, orders: 0 }
      acc[name].total += parseFloat(p.total_amount || 0)
      acc[name].orders += 1
      return acc
    }, {})
  ).sort((a, b) => b.total - a.total)

  // All-time by product (purchase side)
  const bsProduct = Object.values(
    allPos.flatMap(p => p.purchase_order_items || []).reduce((acc, item) => {
      const name = item.products?.name || 'Unknown'
      acc[name] = acc[name] || { name, brand: item.products?.brand || '', total: 0, qty: 0, unit: item.products?.base_unit || '' }
      acc[name].total += parseFloat(item.line_total || 0)
      acc[name].qty += parseFloat(item.qty_ordered || 0)
      return acc
    }, {})
  ).sort((a, b) => b.total - a.total)

  // ── Purchase analytics (date-filtered) ──
  const totalSpend = pos.reduce((s, p) => s + parseFloat(p.total_amount || 0), 0)
  const bySupplier = Object.values(pos.reduce((acc, p) => {
    const name = p.suppliers?.name || 'Unknown'
    acc[name] = acc[name] || { name, total: 0, orders: 0 }
    acc[name].total += parseFloat(p.total_amount || 0); acc[name].orders += 1; return acc
  }, {})).sort((a, b) => b.total - a.total)
  const byProduct = Object.values(pos.flatMap(p => p.purchase_order_items || []).reduce((acc, item) => {
    const name = item.products?.name || 'Unknown'
    acc[name] = acc[name] || { name, brand: item.products?.brand || '', total: 0, qty: 0, unit: item.products?.base_unit || '' }
    acc[name].total += parseFloat(item.line_total || 0); acc[name].qty += parseFloat(item.qty_ordered || 0); return acc
  }, {})).sort((a, b) => b.total - a.total)
  const monthlySpend = Object.entries(pos.reduce((acc, p) => {
    const m = (p.received_date || '').slice(0, 7)
    acc[m] = (acc[m] || 0) + parseFloat(p.total_amount || 0); return acc
  }, {})).sort(([a], [b]) => a.localeCompare(b)).map(([month, total]) => ({
    label: new Date(month + '-01').toLocaleDateString('en-IN', { month: 'short', year: '2-digit' }), total,
  }))

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Reports" sub="Business overview" />

      {/* Tab switcher */}
      <div style={{ display: 'flex', gap: 4, background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, padding: 4, marginBottom: 24, width: 'fit-content' }}>
        {[{ id: 'balance', label: '⚖️ Balance Sheet' }, { id: 'sales', label: '📊 Sales' }, { id: 'purchases', label: '🚚 Purchases' }].map(t => (
          <button key={t.id} onClick={() => setTab(t.id)} style={{
            padding: '8px 18px', borderRadius: 7, border: 'none',
            background: tab === t.id ? 'var(--ink)' : 'transparent',
            color: tab === t.id ? '#fff' : 'var(--text2)',
            cursor: 'pointer', fontSize: 13, fontFamily: 'var(--font)', fontWeight: 700,
          }}>{t.label}</button>
        ))}
      </div>

      {/* ── BALANCE SHEET TAB ── */}
      {tab === 'balance' && (
        loading ? <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'center', height: '40vh' }}><Spinner size={36} /></div> :
          <div>
            {/* Top P&L summary */}
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 20 }}>
              <Card style={{ padding: '20px 24px', borderLeft: '4px solid var(--green)' }}>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Total Sales (All Time)</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 28, fontWeight: 900, color: 'var(--green)' }}>{fmt(totalRevenue)}</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>{totalBills} bills</div>
              </Card>
              <Card style={{ padding: '20px 24px', borderLeft: '4px solid var(--red)' }}>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Total Purchases (All Time)</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 28, fontWeight: 900, color: 'var(--red)' }}>{fmt(totalPurchaseSpend)}</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>{allPos.length} orders received</div>
              </Card>
              <Card style={{ padding: '20px 24px', borderLeft: `4px solid ${grossProfit >= 0 ? 'var(--blue)' : 'var(--red)'}` }}>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Gross Profit</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 28, fontWeight: 900, color: grossProfit >= 0 ? 'var(--blue)' : 'var(--red)' }}>{fmt(grossProfit)}</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 4 }}>Margin: {grossMarginPct}%</div>
              </Card>
            </div>

            {/* Liabilities & receivables */}
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 16, marginBottom: 20 }}>
              <Card style={{ padding: '20px 24px' }}>
                <div style={{ fontWeight: 800, fontSize: 15, marginBottom: 14, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                  <span>Supplier Payables</span>
                  <span style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--red)' }}>{fmt(totalSupplierOwed)}</span>
                </div>
                {suppliers.filter(s => s.balance > 0).length === 0
                  ? <div style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 13 }}>✓ No outstanding payables</div>
                  : suppliers.filter(s => s.balance > 0).sort((a, b) => b.balance - a.balance).map(s => (
                    <div key={s.id} style={{ display: 'flex', justifyContent: 'space-between', padding: '7px 0', borderBottom: '1px solid var(--border)', fontSize: 13 }}>
                      <span style={{ fontWeight: 700 }}>{s.name}</span>
                      <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: 'var(--red)' }}>{fmt(s.balance)}</span>
                    </div>
                  ))
                }
              </Card>
              <Card style={{ padding: '20px 24px' }}>
                <div style={{ fontWeight: 800, fontSize: 15, marginBottom: 14, display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                  <span>Customer Receivables</span>
                  <span style={{ fontFamily: 'var(--mono)', fontSize: 18, fontWeight: 900, color: 'var(--amber)' }}>{fmt(totalCustomerCredit)}</span>
                </div>
                {customers.filter(c => c.balance > 0).length === 0
                  ? <div style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 13 }}>✓ No outstanding receivables</div>
                  : customers.filter(c => c.balance > 0).sort((a, b) => b.balance - a.balance).map(c => (
                    <div key={c.id} style={{ display: 'flex', justifyContent: 'space-between', padding: '7px 0', borderBottom: '1px solid var(--border)', fontSize: 13 }}>
                      <span style={{ fontWeight: 700 }}>{c.name}</span>
                      <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: 'var(--amber)' }}>{fmt(c.balance)}</span>
                    </div>
                  ))
                }
              </Card>
            </div>

            {/* Net position summary box */}
            <Card style={{ padding: '20px 28px', marginBottom: 20, background: 'var(--ink)', border: 'none' }}>
              <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16 }}>
                {[
                  { l: 'Gross Profit', v: fmt(grossProfit), c: grossProfit >= 0 ? '#6ee7b7' : '#fca5a5' },
                  { l: 'Less: Supplier Owed', v: `− ${fmt(totalSupplierOwed)}`, c: '#fca5a5' },
                  { l: 'Add: Customer Due', v: `+ ${fmt(totalCustomerCredit)}`, c: '#fde68a' },
                  { l: 'Net Position', v: fmt(netPosition), c: netPosition >= 0 ? '#6ee7b7' : '#fca5a5', big: true },
                ].map(s => (
                  <div key={s.l}>
                    <div style={{ fontSize: 10, color: 'rgba(255,255,255,0.5)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>{s.l}</div>
                    <div style={{ fontFamily: 'var(--mono)', fontSize: s.big ? 24 : 18, fontWeight: 900, color: s.c }}>{s.v}</div>
                  </div>
                ))}
              </div>
            </Card>

            {/* Product profit margin table */}
            <Card style={{ marginBottom: 20 }}>
              <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                <div>
                  <div style={{ fontWeight: 800, fontSize: 15 }}>Product Profit Margins</div>
                  <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>
                    Based on current cost price × units sold. Cost price updates automatically when you receive a PO.
                  </div>
                </div>
              </div>
              {productMargins.length === 0
                ? <div style={{ padding: 32, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No sales data yet</div>
                : <Table
                  columns={[
                    {
                      key: 'name', label: 'Product', render: r => (
                        <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                      )
                    },
                    { key: 'sell', label: 'Sell Price', right: true, mono: true, render: r => fmt(r.sell) },
                    { key: 'cost', label: 'Cost Price', right: true, mono: true, dim: true, render: r => fmt(r.cost) },
                    { key: 'revenue', label: 'Revenue', right: true, mono: true, render: r => fmt(r.revenue) },
                    { key: 'cogs', label: 'COGS', right: true, mono: true, dim: true, render: r => fmt(r.cogs) },
                    {
                      key: 'profit', label: 'Profit', right: true, bold: true, mono: true, render: r => (
                        <span style={{ color: r.profit >= 0 ? 'var(--green)' : 'var(--red)' }}>{fmt(r.profit)}</span>
                      )
                    },
                    {
                      key: 'margin', label: 'Margin %', right: true, render: r => {
                        const pct = parseFloat(r.margin)
                        const c = pct >= 20 ? 'var(--green)' : pct >= 10 ? 'var(--amber)' : 'var(--red)'
                        return (
                          <div style={{ display: 'flex', alignItems: 'center', gap: 8, justifyContent: 'flex-end' }}>
                            <div style={{ width: 50, height: 5, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                              <div style={{ height: '100%', background: c, borderRadius: 4, width: `${Math.min(pct, 100)}%` }} />
                            </div>
                            <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: c, minWidth: 36 }}>{r.margin}%</span>
                          </div>
                        )
                      }
                    },
                  ]}
                  rows={productMargins}
                  emptyMsg="No data"
                />
              }
            </Card>

            {/* All-time: purchase by supplier + by product side by side */}
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 16 }}>
              <Card>
                <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', fontWeight: 800, fontSize: 15 }}>All-Time Spend by Supplier</div>
                {bsSupplier.length === 0
                  ? <div style={{ padding: 24, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                  : bsSupplier.map(s => (
                    <div key={s.name} style={{ padding: '10px 20px', borderBottom: '1px solid var(--border)' }}>
                      <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 5 }}>
                        <span style={{ fontWeight: 700, fontSize: 14 }}>{s.name}</span>
                        <span style={{ fontFamily: 'var(--mono)', fontWeight: 900 }}>{fmt(s.total)}</span>
                      </div>
                      <div style={{ display: 'flex', gap: 10, alignItems: 'center' }}>
                        <div style={{ flex: 1, height: 5, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                          <div style={{ height: '100%', background: 'var(--blue)', borderRadius: 4, width: `${bsSupplier[0].total ? (s.total / bsSupplier[0].total) * 100 : 0}%` }} />
                        </div>
                        <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, flexShrink: 0 }}>{s.orders} orders</span>
                      </div>
                    </div>
                  ))
                }
              </Card>
              <Card>
                <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', fontWeight: 800, fontSize: 15 }}>All-Time Spend by Product</div>
                {bsProduct.length === 0
                  ? <div style={{ padding: 24, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                  : bsProduct.slice(0, 10).map(p => (
                    <div key={p.name} style={{ padding: '10px 20px', borderBottom: '1px solid var(--border)' }}>
                      <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 5 }}>
                        <div>
                          <span style={{ fontWeight: 700, fontSize: 14 }}>{p.name}</span>
                          {p.brand && <span style={{ fontSize: 11, color: 'var(--text3)', marginLeft: 6 }}>{p.brand}</span>}
                        </div>
                        <span style={{ fontFamily: 'var(--mono)', fontWeight: 900 }}>{fmt(p.total)}</span>
                      </div>
                      <div style={{ display: 'flex', gap: 10, alignItems: 'center' }}>
                        <div style={{ flex: 1, height: 5, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                          <div style={{ height: '100%', background: 'var(--accent)', borderRadius: 4, width: `${bsProduct[0].total ? (p.total / bsProduct[0].total) * 100 : 0}%` }} />
                        </div>
                        <span style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, flexShrink: 0 }}>{p.qty} {p.unit}s</span>
                      </div>
                    </div>
                  ))
                }
              </Card>
            </div>
          </div>
      )}

      {/* ── SALES TAB ── */}
      {tab === 'sales' && (
        loading
          ? <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'center', height: '40vh' }}><Spinner size={36} /></div>
          : <>
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 24 }}>
              {[
                { l: 'Total Revenue', v: fmt(totalRevenue), c: 'var(--accent)' },
                { l: 'Total Bills', v: totalBills, c: 'var(--blue)' },
                { l: 'Average Bill', v: fmt(avgBill), c: 'var(--green)' },
                { l: 'Days Tracked', v: sales.length, c: 'var(--text2)' },
              ].map(s => (
                <Card key={s.l} style={{ padding: '18px 22px' }}>
                  <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>{s.l}</div>
                  <div style={{ fontFamily: 'var(--mono)', fontSize: 26, fontWeight: 900, color: s.c }}>{s.v}</div>
                </Card>
              ))}
            </div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 300px', gap: 20 }}>
              <Card style={{ padding: '20px 24px' }}>
                <div style={{ fontWeight: 800, fontSize: 16, marginBottom: 16 }}>Daily Revenue (Last 30 days)</div>
                <ResponsiveContainer width="100%" height={220}>
                  <BarChart data={chartData.slice(-30)} barSize={16}>
                    <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11, fontWeight: 600 }} axisLine={false} tickLine={false} />
                    <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                    <Tooltip contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13, fontWeight: 700 }} formatter={v => [fmt(v), 'Revenue']} />
                    <Bar dataKey="revenue" fill="var(--accent)" radius={[6, 6, 0, 0]} />
                  </BarChart>
                </ResponsiveContainer>
              </Card>
              <Card style={{ padding: '20px 24px' }}>
                <div style={{ fontWeight: 800, fontSize: 16, marginBottom: 16 }}>Payment Methods</div>
                {payPie.length === 0
                  ? <div style={{ textAlign: 'center', padding: 40, color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                  : <>
                    <ResponsiveContainer width="100%" height={160}>
                      <PieChart>
                        <Pie data={payPie} cx="50%" cy="50%" innerRadius={45} outerRadius={70} dataKey="value" paddingAngle={3}>
                          {payPie.map((_, i) => <Cell key={i} fill={COLORS[i]} />)}
                        </Pie>
                        <Tooltip formatter={v => [fmt(v), 'Revenue']} contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13 }} />
                      </PieChart>
                    </ResponsiveContainer>
                    {payPie.map((d, i) => (
                      <div key={d.name} style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 8 }}>
                        <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
                          <div style={{ width: 10, height: 10, borderRadius: 2, background: COLORS[i] }} />
                          <span style={{ fontSize: 13, fontWeight: 700 }}>{d.name}</span>
                        </div>
                        <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(d.value)}</span>
                      </div>
                    ))}
                  </>
                }
              </Card>
            </div>

            <Card style={{ marginTop: 20 }}>
              <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)' }}>
                <div style={{ fontWeight: 800, fontSize: 15 }}>Discount Loss Breakdown</div>
                <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginTop: 3 }}>
                  Split by manual discount, loyalty instant discount, and loyalty points redeemed.
                </div>
              </div>

              <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 12, padding: '14px 16px', borderBottom: '1px solid var(--border)' }}>
                {[
                  { l: 'Manual Extra Discount', v: manualLossTotal, c: 'var(--green)' },
                  { l: 'Loyalty Instant Discount', v: loyaltyDiscTotal, c: 'var(--blue)' },
                  { l: 'Loyalty Points Used', v: loyaltyPointsTotal, c: 'var(--amber)' },
                  { l: 'Total Discount Loss', v: allDiscountLoss, c: 'var(--red)' },
                ].map(s => (
                  <div key={s.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 12px' }}>
                    <div style={{ fontSize: 10, color: 'var(--text3)', textTransform: 'uppercase', fontWeight: 700, letterSpacing: 0.8, marginBottom: 5 }}>{s.l}</div>
                    <div style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 18, color: s.c }}>{fmt(s.v)}</div>
                  </div>
                ))}
              </div>

              <Table
                columns={[
                  { key: 'bill_number', label: 'Invoice', mono: true, bold: true },
                  { key: 'bill_date', label: 'Date', dim: true, nowrap: true },
                  { key: 'customer_name', label: 'Customer' },
                  { key: 'manualDiscount', label: 'Manual Disc', right: true, mono: true, render: r => <span style={{ color: 'var(--green)', fontWeight: 800 }}>{fmt(r.manualDiscount)}</span> },
                  { key: 'loyaltyDiscount', label: 'Loyalty Disc', right: true, mono: true, render: r => <span style={{ color: 'var(--blue)', fontWeight: 800 }}>{fmt(r.loyaltyDiscount)}</span> },
                  { key: 'pointsUsed', label: 'Loyalty Points', right: true, mono: true, render: r => <span style={{ color: 'var(--amber)', fontWeight: 800 }}>{fmt(r.pointsUsed)}</span> },
                  { key: 'totalDiscount', label: 'Total Disc', right: true, mono: true, render: r => <span style={{ color: 'var(--red)', fontWeight: 900 }}>{fmt(r.totalDiscount)}</span> },
                  { key: 'operatorName', label: 'Given By', render: r => r.operatorName },
                  {
                    key: 'preview', label: '', render: r => (
                      <Btn size="sm" variant="ghost" onClick={() => previewBillById(r.billId)}>👁 Preview</Btn>
                    )
                  },
                ]}
                rows={discountLedger}
                emptyMsg="No discount-loss records found"
              />

              <div style={{ padding: '14px 16px', borderTop: '1px solid var(--border)' }}>
                <div style={{ fontWeight: 800, fontSize: 14, marginBottom: 8 }}>Manual Discount by User</div>
                {manualByUser.length === 0
                  ? <div style={{ color: 'var(--text3)', fontSize: 12, fontWeight: 600 }}>No manual discount entries</div>
                  : manualByUser.map(u => (
                    <div key={u.operatorName} style={{ display: 'flex', justifyContent: 'space-between', padding: '6px 0', borderBottom: '1px dashed var(--border)', fontSize: 13 }}>
                      <span style={{ fontWeight: 700 }}>{u.operatorName} <span style={{ color: 'var(--text3)', fontWeight: 600 }}>({u.bills} bill{u.bills !== 1 ? 's' : ''})</span></span>
                      <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: 'var(--green)' }}>{fmt(u.manualDiscount)}</span>
                    </div>
                  ))}
              </div>
            </Card>
          </>
      )}

      {/* ── PURCHASES TAB ── */}
      {tab === 'purchases' && (
        <div>
          <Card style={{ padding: '16px 20px', marginBottom: 20 }}>
            <div style={{ display: 'flex', gap: 16, alignItems: 'flex-end', flexWrap: 'wrap' }}>
              <div>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>From</div>
                <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)}
                  style={{ padding: '8px 12px', background: 'var(--bg3)', border: '2px solid var(--border)', borderRadius: 9, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, color: 'var(--ink)', outline: 'none' }}
                  onFocus={e => e.target.style.borderColor = 'var(--accent)'} onBlur={e => e.target.style.borderColor = 'var(--border)'} />
              </div>
              <div>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>To</div>
                <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)}
                  style={{ padding: '8px 12px', background: 'var(--bg3)', border: '2px solid var(--border)', borderRadius: 9, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 600, color: 'var(--ink)', outline: 'none' }}
                  onFocus={e => e.target.style.borderColor = 'var(--accent)'} onBlur={e => e.target.style.borderColor = 'var(--border)'} />
              </div>
              {[
                { label: 'This Month', fn: () => { const n = new Date(); setDateFrom(n.toISOString().slice(0, 7) + '-01'); setDateTo(n.toISOString().slice(0, 10)) } },
                { label: 'Last 3M', fn: () => { const n = new Date(); n.setMonth(n.getMonth() - 3); setDateFrom(n.toISOString().slice(0, 10)); setDateTo(new Date().toISOString().slice(0, 10)) } },
                { label: 'This Year', fn: () => { const y = new Date().getFullYear(); setDateFrom(`${y}-01-01`); setDateTo(new Date().toISOString().slice(0, 10)) } },
              ].map(b => (<Btn key={b.label} variant="ghost" size="sm" onClick={b.fn}>{b.label}</Btn>))}
              {purchaseLoading && <Spinner size={18} />}
            </div>
          </Card>

          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 24 }}>
            {[
              { l: 'Total Spent', v: fmt(totalSpend), c: 'var(--red)' },
              { l: 'POs Received', v: pos.length, c: 'var(--blue)' },
              { l: 'Suppliers Used', v: bySupplier.length, c: 'var(--green)' },
            ].map(s => (
              <Card key={s.l} style={{ padding: '18px 22px' }}>
                <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>{s.l}</div>
                <div style={{ fontFamily: 'var(--mono)', fontSize: 26, fontWeight: 900, color: s.c }}>{s.v}</div>
              </Card>
            ))}
          </div>

          <div style={{ display: 'grid', gridTemplateColumns: '1fr 320px', gap: 20, marginBottom: 20 }}>
            <Card style={{ padding: '20px 24px' }}>
              <div style={{ fontWeight: 800, fontSize: 16, marginBottom: 16 }}>Monthly Spend</div>
              {monthlySpend.length === 0
                ? <div style={{ textAlign: 'center', padding: 40, color: 'var(--text3)', fontWeight: 600 }}>No data for this period</div>
                : <ResponsiveContainer width="100%" height={200}>
                  <BarChart data={monthlySpend} barSize={28}>
                    <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11, fontWeight: 600 }} axisLine={false} tickLine={false} />
                    <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                    <Tooltip contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13 }} formatter={v => [fmt(v), 'Spent']} />
                    <Bar dataKey="total" fill="var(--blue)" radius={[6, 6, 0, 0]} />
                  </BarChart>
                </ResponsiveContainer>
              }
            </Card>
            <Card style={{ padding: '20px 24px' }}>
              <div style={{ fontWeight: 800, fontSize: 16, marginBottom: 14 }}>By Supplier</div>
              {bySupplier.length === 0
                ? <div style={{ textAlign: 'center', padding: 20, color: 'var(--text3)', fontWeight: 600 }}>No data</div>
                : bySupplier.map(s => (
                  <div key={s.name} style={{ marginBottom: 12 }}>
                    <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4 }}>
                      <span style={{ fontSize: 13, fontWeight: 700 }}>{s.name}</span>
                      <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, fontSize: 13 }}>{fmt(s.total)}</span>
                    </div>
                    <div style={{ height: 6, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                      <div style={{ height: '100%', background: 'var(--blue)', borderRadius: 4, width: `${(s.total / bySupplier[0].total) * 100}%`, transition: 'width 0.4s' }} />
                    </div>
                    <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 600, marginTop: 2 }}>{s.orders} order{s.orders !== 1 ? 's' : ''}</div>
                  </div>
                ))
              }
            </Card>
          </div>

          <Card>
            <div style={{ padding: '14px 20px', borderBottom: '2px solid var(--border)', fontWeight: 800, fontSize: 15 }}>Spend by Product</div>
            {byProduct.length === 0
              ? <div style={{ padding: 32, textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No purchase data for this period</div>
              : <Table
                columns={[
                  {
                    key: 'name', label: 'Product', render: r => (
                      <div><div style={{ fontWeight: 700 }}>{r.name}</div><div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600 }}>{r.brand}</div></div>
                    )
                  },
                  { key: 'qty', label: 'Total Qty', right: true, mono: true, render: r => `${r.qty} ${r.unit}s` },
                  { key: 'total', label: 'Total Spent', right: true, bold: true, mono: true, render: r => fmt(r.total) },
                  {
                    key: 'bar', label: '', render: r => (
                      <div style={{ width: 120, height: 6, background: 'var(--bg3)', borderRadius: 4, overflow: 'hidden' }}>
                        <div style={{ height: '100%', background: 'var(--accent)', borderRadius: 4, width: `${byProduct[0]?.total ? (r.total / byProduct[0].total) * 100 : 0}%` }} />
                      </div>
                    )
                  },
                ]}
                rows={byProduct} emptyMsg="No data"
              />
            }
          </Card>
        </div>
      )}

      <Modal open={!!discountPreview} onClose={() => setDiscountPreview(null)} title={`Bill Detail — ${discountPreview?.bill_number}`} width={420}>
        {discountPreview && (
          <div>
            <div style={{ textAlign: 'center', marginBottom: 20 }}>
              <div style={{ fontWeight: 900, fontSize: 20 }}>BILL PREVIEW</div>
              <div style={{ color: 'var(--text3)', fontWeight: 600 }}>{new Date(discountPreview.created_at).toLocaleString()}</div>
            </div>
            <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 8, fontSize: 14 }}>
              <span style={{ fontWeight: 700 }}>Bill #</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 800 }}>{discountPreview.bill_number}</span>
            </div>
            <div style={{ marginBottom: 12, borderTop: '1px solid var(--border)', paddingTop: 10 }}>
              {discountPreview.items?.map((it, i) => (
                <div key={i} style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 4, fontSize: 13 }}>
                  <span>{it.qty} {it.unit} × {it.name}</span>
                  <span style={{ fontFamily: 'var(--mono)' }}>{fmt(it.total)}</span>
                </div>
              ))}
            </div>
            <div style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 6, fontSize: 13 }}>
              <span style={{ fontWeight: 700 }}>Discount</span>
              <span style={{ fontFamily: 'var(--mono)', color: 'var(--green)' }}>− {fmt(discountPreview.discount || 0)}</span>
            </div>
            <div style={{ borderTop: '2.5px solid var(--ink)', paddingTop: 10, display: 'flex', justifyContent: 'space-between', fontWeight: 900, fontSize: 18 }}>
              <span>TOTAL</span>
              <span>{fmt(discountPreview.total_amount)}</span>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}

// ══════════════════════════════════════════════════════════════
// SUPPLIERS — manage suppliers + view outstanding
// ══════════════════════════════════════════════════════════════
export function Suppliers() {
  const { user } = useAuth()
  const [suppliers, setSuppliers] = useState([])
  const [loading, setLoading] = useState(true)
  const [selected, setSelected] = useState(null)
  const [ledger, setLedger] = useState([])
  const [payModal, setPayModal] = useState(null)
  const [payType, setPayType] = useState('cash')
  const [refNum, setRefNum] = useState('')
  const [amount, setAmount] = useState('')
  const [notes, setNotes] = useState('')
  const [saving, setSaving] = useState(false)
  const [addModal, setAddModal] = useState(false)
  const [editSuppModal, setEditSuppModal] = useState(null)
  const [editSuppForm, setEditSuppForm] = useState({})
  const [editSuppSaving, setEditSuppSaving] = useState(false)
  const [form, setForm] = useState({ name: '', contact_person: '', phone: '', gstin: '' })

  useEffect(() => { load() }, [])

  async function load() {
    setLoading(true)
    const { data } = await supabase.from('suppliers').select('*, profiles!suppliers_updated_by_fkey(username, full_name)').eq('is_active', true).order('name')
    setSuppliers(data || [])
    setLoading(false)
  }

  async function openSupplier(s) {
    setSelected(s)
    const { data } = await supabase.from('supplier_ledger')
      .select('*').eq('supplier_id', s.id).order('created_at', { ascending: false }).limit(20)
    setLedger(data || [])
  }

  async function addSupplier() {
    if (!form.name) { toast.error('Name required'); return }
    setSaving(true)
    const { error } = await supabase.from('suppliers').insert({
      name: form.name, contact_person: form.contact_person || null,
      phone: form.phone || null, gstin: form.gstin || null,
      updated_by: user?.id || null,
    })
    if (error) { toast.error(error.message); setSaving(false); return }
    toast.success('Supplier added!')
    setAddModal(false); setForm({ name: '', contact_person: '', phone: '', gstin: '' }); load(); setSaving(false)
  }

  async function saveEditSupplier() {
    setEditSuppSaving(true)
    const { error } = await supabase.from('suppliers').update({
      name: editSuppForm.name, contact_person: editSuppForm.contact_person || null,
      phone: editSuppForm.phone || null, gstin: editSuppForm.gstin || null,
      updated_by: user?.id || null,
      updated_at: new Date().toISOString(),
    }).eq('id', editSuppModal.id)
    if (error) { toast.error(error.message); setEditSuppSaving(false); return }
    toast.success('Supplier updated!')
    setEditSuppModal(null); setSelected(null); load(); setEditSuppSaving(false)
  }

  async function deleteSupplier(s) {
    const { data: pos } = await supabase.from('purchase_orders')
      .select('id').eq('supplier_id', s.id).eq('status', 'ordered').limit(1)
    if (pos?.length) { toast.error('Cannot delete — supplier has open purchase orders'); return }
    await supabase.from('suppliers').update({ is_active: false, updated_by: user?.id || null }).eq('id', s.id)
    toast.success(`${s.name} deleted`)
    setSelected(null); load()
  }

  async function recordPayment() {
    const amt = parseFloat(amount)
    if (!amt || amt <= 0) { toast.error('Enter valid amount'); return }
    if (amt > parseFloat(payModal.balance || 0)) {
      toast.error(`Amount exceeds balance owed (${fmt(payModal.balance)})`); return
    }
    setSaving(true)
    try {
      const { error } = await supabase.rpc('record_supplier_payment', {
        p_supplier_id: payModal.id,
        p_amount:      amt,
        p_pay_type:    payType,
        p_notes:       notes || null,
        p_reference:   refNum || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Cash counter log — best-effort.
      if (payType === 'cash') {
        try {
          await logCashMovement({
            amount:        parseFloat(amt.toFixed(2)),
            direction:     'out',
            sourceType:    'supplier_payment',
            sourceId:      payModal.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              supplier_id:   payModal.id,
              supplier_name: payModal.name,
              amount:        parseFloat(amt.toFixed(2)),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Payment of ${fmt(amt)} recorded`)
      setPayModal(null); setAmount(''); setNotes(''); setPayType('cash'); setRefNum(''); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  async function cancelSupplierEntry(entry) {
    if (entry.notes?.includes('[REVERSED]')) { toast.error('Already reversed'); return }
    if (!window.confirm(`Reverse this ${entry.entry_type} of ${fmt(entry.amount)}?`)) return
    setSaving(true)
    try {
      const { error } = await supabase.rpc('reverse_supplier_entry', {
        p_entry_id:    entry.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error
      toast.success('Entry reversed')
      openSupplier(selected); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }

  const totalOwed = suppliers.reduce((s, x) => s + parseFloat(x.balance || 0), 0)

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Suppliers" sub={`${suppliers.length} suppliers`}
        actions={<Btn onClick={() => setAddModal(true)} variant="primary">+ Add Supplier</Btn>}
      />
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,1fr)', gap: 16, marginBottom: 24 }}>
        <Card style={{ padding: '16px 20px' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Total Suppliers</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--blue)' }}>{suppliers.length}</div></Card>
        <Card style={{ padding: '16px 20px' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>With Balance</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--amber)' }}>{suppliers.filter(s => s.balance > 0).length}</div></Card>
        <Card style={{ padding: '16px 20px', borderLeft: '4px solid var(--red)' }}><div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 6 }}>Total Owed</div><div style={{ fontFamily: 'var(--mono)', fontSize: 24, fontWeight: 900, color: 'var(--red)' }}>{fmt(totalOwed)}</div></Card>
      </div>
      <Card>
        <Table loading={loading}
          columns={[
            { key: 'name', label: 'Name', bold: true },
            { key: 'contact_person', label: 'Contact', dim: true, render: r => r.contact_person || '—' },
            { key: 'phone', label: 'Phone', dim: true, render: r => r.phone || '—' },
            { key: 'gstin', label: 'GSTIN', mono: true, dim: true, render: r => r.gstin || '—' },
            {
              key: 'balance', label: 'Owed', right: true, render: r => (
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: r.balance > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(r.balance || 0)}</span>
              )
            },
          ]}
          rows={suppliers}
          onRowClick={openSupplier}
          emptyMsg="No suppliers"
        />
      </Card>

      {/* Supplier detail modal */}
      <Modal open={!!selected} onClose={() => setSelected(null)} title={selected?.name} width={520}>
        {selected && (
          <div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10, marginBottom: 16 }}>
              {[
                { l: 'Contact', v: selected.contact_person || '—' },
                { l: 'Phone', v: selected.phone || '—' },
                { l: 'GSTIN', v: selected.gstin || '—' },
                { l: 'Balance Owed', v: <span style={{ color: selected.balance > 0 ? 'var(--red)' : 'var(--green)', fontWeight: 900 }}>{fmt(selected.balance || 0)}</span> },
              ].map(r => (
                <div key={r.l} style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px' }}>
                  <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>{r.l}</div>
                  <div style={{ fontSize: 14, fontWeight: 700 }}>{r.v}</div>
                </div>
              ))}
              <div style={{ background: 'var(--bg3)', borderRadius: 10, padding: '10px 14px', gridColumn: 'span 2' }}>
                <div style={{ fontSize: 10, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 3 }}>Last Updated By</div>
                <div style={{ fontSize: 14, fontWeight: 700 }}>
                  {selected.profiles?.full_name || selected.profiles?.username || 'System / Initial'}
                </div>
              </div>
            </div>
            <div style={{ fontWeight: 800, fontSize: 13, color: 'var(--text2)', marginBottom: 10, textTransform: 'uppercase', letterSpacing: 1 }}>Payment Ledger</div>
            {ledger.map((e, i) => (
              <div key={i} style={{ display: 'grid', gridTemplateColumns: '90px 1fr auto auto auto', gap: 10, padding: '9px 0', borderBottom: '1px solid var(--border)', fontSize: 13, alignItems: 'center' }}>
                <span style={{ color: 'var(--text3)', fontWeight: 600, fontSize: 12 }}>{new Date(e.created_at).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' })}</span>
                <span style={{ color: e.notes?.includes('[CANCELLED]') ? 'var(--red)' : e.notes?.includes('[REVERSED]') ? 'var(--blue)' : 'var(--text2)', fontWeight: e.notes?.includes('[') ? 700 : 600, fontSize: 12 }} className="truncate">{e.notes || '—'}</span>
                <span style={{ background: e.entry_type === 'debit' ? 'var(--red-bg)' : 'var(--green-bg)', color: e.entry_type === 'debit' ? 'var(--red)' : 'var(--green)', borderRadius: 20, padding: '2px 9px', fontSize: 11, fontWeight: 700, flexShrink: 0 }}>
                  {e.entry_type === 'debit' ? '▲ owed' : '▼ paid'}
                </span>
                <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: e.entry_type === 'debit' ? 'var(--red)' : 'var(--green)', flexShrink: 0 }}>{fmt(e.amount)}</span>
                {!e.notes?.includes('[') ? (
                  <button onClick={() => cancelSupplierEntry(e)} style={{ background: 'none', border: 'none', cursor: 'pointer', fontSize: 14, padding: 4, opacity: 0.6 }}>✕</button>
                ) : <div style={{ width: 22 }} />}
              </div>
            ))}
            {!ledger.length && <div style={{ color: 'var(--text3)', textAlign: 'center', padding: 16, fontWeight: 600 }}>No ledger entries yet</div>}
            <ActionBar actions={[
              { icon: '✏️', label: 'Edit', color: 'var(--blue)', onClick: () => { setEditSuppForm({ name: selected.name, contact_person: selected.contact_person || '', phone: selected.phone || '', gstin: selected.gstin || '' }); setEditSuppModal(selected) } },
              (selected.balance || 0) > 0 && { icon: '💰', label: 'Record Payment', color: 'var(--green)', filled: true, onClick: () => setPayModal(selected) },
              { icon: '🗑', label: 'Delete Supplier', color: 'var(--red)', onClick: () => deleteSupplier(selected) },
            ]} />
          </div>
        )}
      </Modal>

      {/* Edit Supplier modal */}
      <Modal open={!!editSuppModal} onClose={() => setEditSuppModal(null)} title={`Edit — ${editSuppModal?.name}`} width={420}>
        {editSuppModal && (
          <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
            <Input label="Name *" value={editSuppForm.name} onChange={e => setEditSuppForm(f => ({ ...f, name: e.target.value }))} autoFocus />
            <Input label="Contact Person" value={editSuppForm.contact_person} onChange={e => setEditSuppForm(f => ({ ...f, contact_person: e.target.value }))} />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
              <Input label="Phone" value={editSuppForm.phone} onChange={e => setEditSuppForm(f => ({ ...f, phone: e.target.value }))} />
              <Input label="GSTIN" value={editSuppForm.gstin} onChange={e => setEditSuppForm(f => ({ ...f, gstin: e.target.value }))} />
            </div>
            <Btn onClick={saveEditSupplier} variant="primary" size="lg" style={{ width: '100%' }} loading={editSuppSaving}>Save Changes</Btn>
          </div>
        )}
      </Modal>

      {/* Add Supplier modal */}
      <Modal open={addModal} onClose={() => setAddModal(false)} title="Add Supplier" width={420}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 14 }}>
          <Input label="Name *" value={form.name} onChange={e => setForm(f => ({ ...f, name: e.target.value }))} autoFocus />
          <Input label="Contact Person" value={form.contact_person} onChange={e => setForm(f => ({ ...f, contact_person: e.target.value }))} />
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Input label="Phone" value={form.phone} onChange={e => setForm(f => ({ ...f, phone: e.target.value }))} />
            <Input label="GSTIN" value={form.gstin} onChange={e => setForm(f => ({ ...f, gstin: e.target.value }))} />
          </div>
          <Btn onClick={addSupplier} variant="primary" size="lg" style={{ width: '100%' }} loading={saving}>Add Supplier</Btn>
        </div>
      </Modal>

      {/* Pay supplier modal */}
      <Modal open={!!payModal} onClose={() => { setPayModal(null); setAmount(''); setNotes(''); setPayType('cash'); setRefNum('') }} title={`Pay — ${payModal?.name}`} width={420}>
        {payModal && (
          <div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: '14px 18px', marginBottom: 20, display: 'flex', justifyContent: 'space-between' }}>
              <span style={{ color: 'var(--text2)', fontWeight: 700 }}>Balance Owed</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: 'var(--red)' }}>{fmt(payModal.balance || 0)}</span>
            </div>
            <div style={{ fontWeight: 800, fontSize: 12, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 8 }}>Payment Method</div>
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 6, marginBottom: 12 }}>
              {[{ id: 'cash', label: 'Cash' }, { id: 'upi', label: 'UPI' }, { id: 'bank', label: 'Bank' }, { id: 'cheque', label: 'Cheque' }].map(m => (
                <button key={m.id} onClick={() => setPayType(m.id)} style={{
                  padding: '8px 4px', borderRadius: 8, border: `2px solid ${payType === m.id ? 'var(--green)' : 'var(--border)'}`,
                  background: payType === m.id ? 'var(--green-bg)' : 'var(--bg)', cursor: 'pointer', fontWeight: 700, fontSize: 11,
                }}>{m.label}</button>
              ))}
            </div>
            <Input label="Amount Paid ₹" type="number" min={1} value={amount} onChange={e => setAmount(e.target.value)} style={{ marginBottom: 12 }} autoFocus />
            {payType !== 'cash' && (
              <Input label="Reference" value={refNum} onChange={e => setRefNum(e.target.value)} placeholder="UTR / cheque / tx id" style={{ marginBottom: 12 }} />
            )}
            <Input label="Notes" value={notes} onChange={e => setNotes(e.target.value)} placeholder="Bank transfer / cash…" style={{ marginBottom: 20 }} />
            <Btn onClick={recordPayment} variant="success" size="lg" style={{ width: '100%' }} loading={saving}>✓ Record Payment</Btn>
          </div>
        )}
      </Modal>
    </div>
  )
}

// ══════════════════════════════════════════════════════════════
// STOCK LEDGER — per-product movement history
// ══════════════════════════════════════════════════════════════
export function StockLedger() {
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
export function ActivityLog() {
  const [logs, setLogs] = useState([])
  const [loading, setLoading] = useState(true)
  const [search, setSearch] = useState('')
  const [type, setType] = useState('all')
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
      .select('id,created_at,movement_at,direction,amount,source_type,source_id,payment_method,reference_number,details,recorded_by')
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
      return {
        id: `cash-counter-${r.id}`,
        created_at: r.created_at || r.movement_at,
        entryKind: 'cash',
        typeLabel: `Counter ${isIn ? 'IN' : 'OUT'} (${String(r.source_type || 'manual').replaceAll('_', ' ')})`,
        entityType: 'cash_counter',
        entityId: r.source_id || null,
        title: 'Cash Counter',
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
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader title="Activity Log" sub="Full audit trail of all stock & system changes"
        actions={<Btn onClick={load} variant="ghost" size="sm">↻ Refresh</Btn>}
      />

      <div style={{ display: 'flex', gap: 12, marginBottom: 24, flexWrap: 'wrap' }}>
        <div style={{ flex: 1, minWidth: 200 }}>
          <Input placeholder="Search product, brand or notes..." value={search} onChange={e => setSearch(e.target.value)} />
        </div>
        <div style={{ width: 140 }}>
          <Input type="date" label="From" value={dateFrom} onChange={e => setDateFrom(e.target.value)} />
        </div>
        <div style={{ width: 140 }}>
          <Input type="date" label="To" value={dateTo} onChange={e => setDateTo(e.target.value)} />
        </div>
        <div style={{ width: 140 }}>
          <Select label="Type" value={type} onChange={e => setType(e.target.value)} options={[
            { value: 'all', label: 'All Types' },
            { value: 'stock', label: 'Stock' },
            { value: 'cash', label: 'Cash / Ledger' },
            { value: 'po', label: 'PO Changes' },
            { value: 'bill', label: 'Bill Changes' },
            { value: 'customer', label: 'Customer Changes' },
            { value: 'supplier', label: 'Supplier Changes' },
            { value: 'user', label: 'User Changes' },
          ]} />
        </div>
      </div>

      <Card>
        <Table
          loading={loading}
          columns={[
            { key: 'created_at', label: 'Date', dim: true, render: r => new Date(r.created_at).toLocaleString('en-IN', { day: '2-digit', month: 'short', hour: '2-digit', minute: '2-digit' }) },
            {
              key: 'target', label: 'Target', bold: true, render: r => (
                <div>
                  <div>{r.title || '—'}</div>
                  <div style={{ fontSize: 10, color: 'var(--text3)', textTransform: 'uppercase' }}>{r.subtitle || ''}</div>
                </div>
              )
            },
            {
              key: 'change', label: 'Change / Info', right: true, render: r => {
                const isCash = r.entryKind === 'cash'
                const isStock = r.entryKind === 'stock'
                if (!isCash && !isStock) return <span style={{ fontSize: 12, fontWeight: 700, color: 'var(--text2)' }}>{r.typeLabel}</span>
                return (
                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, color: parseFloat(r.changeValue) > 0 ? 'var(--green)' : 'var(--red)' }}>
                    {parseFloat(r.changeValue) > 0 ? '+' : ''}
                    {isCash ? fmt(r.changeValue || 0) : (r.changeValue || 0)}
                  </span>
                )
              }
            },
            {
              key: 'type', label: 'Type', render: r => {
                const t = normalizeType(r)
                const color = t === 'stock' ? 'var(--blue)' : t === 'cash' ? 'var(--green)' : t === 'po' ? 'var(--amber)' : t === 'bill' ? 'var(--green)' : t === 'customer' ? 'var(--purple)' : t === 'supplier' ? 'var(--red)' : 'var(--text2)'
                return <span style={{ background: color + '18', color, borderRadius: 20, padding: '3px 10px', fontSize: 11, fontWeight: 800, textTransform: 'uppercase' }}>{t}</span>
              }
            },
            {
              key: 'operator', label: 'Operator', render: r => {
                const opName = r.operatorName || 'System'
                const initial = opName === 'System' ? 'S' : opName.charAt(0).toUpperCase()
                return (
                  <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                    <div style={{ width: 22, height: 22, borderRadius: 6, background: 'var(--bg3)', display: 'flex', alignItems: 'center', justifyContent: 'center', fontSize: 10, fontWeight: 900, color: 'var(--accent)' }}>
                      {initial}
                    </div>
                    <span style={{ fontSize: 13, fontWeight: 700 }}>{opName}</span>
                  </div>
                )
              }
            },
            { key: 'notes', label: 'Notes', dim: true, render: r => r.notes || '—' },
            {
              key: 'values', label: 'Changes (Old → New)', render: r => {
                if (!r.oldValues && !r.newValues) return <span style={{ color: 'var(--text3)' }}>—</span>
                const keys = [...new Set([...Object.keys(r.oldValues || {}), ...Object.keys(r.newValues || {})])]
                const changes = keys.filter(k => (r.oldValues?.[k] !== r.newValues?.[k]) && !['updated_at', 'updated_by'].includes(k))
                if (!changes.length) return <span style={{ fontSize: 11, color: 'var(--text3)' }}>No values logged</span>
                return (
                  <details style={{ cursor: 'pointer', maxWidth: 300 }}>
                    <summary style={{ fontSize: 11, fontWeight: 800, color: 'var(--accent)' }}>{changes.length} fields changed</summary>
                    <div style={{ marginTop: 6, display: 'flex', flexDirection: 'column', gap: 4 }}>
                      {changes.map(k => (
                        <div key={k} style={{ fontSize: 10.5, lineHeight: 1.4, padding: '4px 6px', background: 'var(--bg3)', borderRadius: 6, border: '1px solid var(--border)' }}>
                          <div style={{ fontWeight: 800, color: 'var(--text2)', textTransform: 'uppercase', fontSize: 9 }}>{k.replaceAll('_', ' ')}</div>
                          <div style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                             <span style={{ color: 'var(--red)', textDecoration: 'line-through', opacity: 0.7 }}>{String(r.oldValues?.[k] ?? 'None')}</span>
                             <span style={{ color: 'var(--text3)' }}>→</span>
                             <span style={{ color: 'var(--green)', fontWeight: 700 }}>{String(r.newValues?.[k] ?? 'None')}</span>
                          </div>
                        </div>
                      ))}
                    </div>
                  </details>
                )
              }
            },
            {
              key: 'action', label: '', render: r => {
                if (r.billId) {
                  return <Btn size="sm" variant="ghost" onClick={async () => {
                    const { data: bill } = await supabase.from('bills').select('*, bill_items(*, products(name))').eq('id', r.billId).single()
                    if (bill) {
                      setPreviewBill({
                        ...bill,
                        items: bill.bill_items.map(bi => ({ name: bi.products.name, qty: bi.qty, unit: bi.sale_unit, total: bi.line_total }))
                      })
                    }
                  }}>👁 Preview</Btn>
                }
                return null
              }
            },
          ]}
          rows={filtered}
          emptyMsg="No activity recorded"
        />
      </Card>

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
export function ReturnsHistory() {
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
        .select('*, products(name, brand)')
        .eq('return_id', ret.id)
      if (error) throw error
      setDetModal({ ...ret, items: data || [] })
    } catch (e) {
      toast.error('Failed to load return items')
    }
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
        {detModal && (
          <div>
            <div style={{ marginBottom: 20, padding: 12, border: '2px solid var(--border)', borderRadius: 12, background: 'var(--bg3)' }}>
               <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', marginBottom: 4 }}>Return Information</div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 13, fontWeight: 700 }}>
                  <span>Refunded Amount</span>
                  <span style={{ color: 'var(--red)', fontWeight: 900 }}>{fmt(detModal.total_refund)}</span>
               </div>
               <div style={{ display: 'flex', justifyContent: 'space-between', fontSize: 12, color: 'var(--text2)', marginTop: 4 }}>
                  <span>Return Date</span>
                  <span>{new Date(detModal.created_at).toLocaleString()}</span>
               </div>
            </div>

            <Table
              columns={[
                { key: 'name', label: 'Product', render: r => (
                  <div>
                    <div style={{ fontWeight: 700 }}>{r.products?.name}</div>
                    <div style={{ fontSize: 10, color: 'var(--text3)' }}>{r.products?.brand}</div>
                  </div>
                )},
                { key: 'qty', label: 'Qty Returned', right: true, render: r => <span style={{ fontWeight: 800 }}>{r.qty_returned}</span> },
                { key: 'amount', label: 'Refund', right: true, render: r => <span style={{ fontWeight: 700 }}>{fmt(r.refund_amount)}</span> }
              ]}
              rows={detModal.items}
            />
            
            <div style={{ marginTop: 20, display: 'flex', justifyContent: 'flex-end' }}>
              <Btn onClick={() => setDetModal(null)}>Close</Btn>
            </div>
          </div>
        )}
      </Modal>
    </div>
  )
}
