// Inventory — Stock + Products + Supplier Links
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Select, Modal, Badge, fmt, PageHeader, Table, Spinner } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'
import ActionBar from '../components/ActionBar'
import { logActivity } from '../lib/activity'

const UNITS = ['piece', 'box', 'sheet', 'metre', 'kg', 'litre', 'dozen', 'ream', 'packet', 'roll'].map(u => ({ value: u, label: u }))
const statusColor = s => s === 'out' ? 'var(--red)' : s === 'low' ? 'var(--amber)' : 'var(--green)'

function Inventory({ initialTab }) {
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
  const [form, setForm] = useState({ name: '', brand: '', category_id: '', base_unit: 'piece', base_price: '', cost_price: '', barcode: '', tax_rate: '', discount_ineligible: false, return_ineligible: false, is_stock_tracked: true })
  const [addSaving, setAddSaving] = useState(false)
  const [editProdModal, setEditProdModal] = useState(null)
  const [editProdForm, setEditProdForm] = useState({})
  const [editProdSaving, setEditProdSaving] = useState(false)

  // Inline "+ New Category" creator (used by both Add & Edit forms)
  const [newCatModal, setNewCatModal] = useState(null) // 'add' | 'edit'
  const [newCatName, setNewCatName] = useState('')
  const [newCatSaving, setNewCatSaving] = useState(false)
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

  const [looseProductId, setLooseProductId] = useState(null)

  useEffect(() => {
    supabase.from('promo_settings').select('loose_product_id').eq('id', 1).single()
      .then(({ data }) => { if (data?.loose_product_id) setLooseProductId(data.loose_product_id) })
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
        .select('id, hsn_code, tax_rate, category_id, discount_ineligible, return_ineligible, is_stock_tracked, categories(id,name), unit_conversions(*), product_price_tiers(*), profiles!products_updated_by_fkey(username, full_name)')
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
        return_ineligible: detailMap[id]?.return_ineligible,
        is_stock_tracked: detailMap[id]?.is_stock_tracked !== false,
        hsn_code: detailMap[id]?.hsn_code,
        tax_rate: detailMap[id]?.tax_rate,
        category_id: detailMap[id]?.category_id,
        image_url: detailMap[id]?.image_url,
        updated_by: detailMap[id]?.profiles ? detailMap[id].profiles.full_name || detailMap[id].profiles.username : null,
      }
    })
    setRows(enriched)
    setCats(catsRes.data || [])
    setSuppliers(supps.data || [])
    setLoading(false)
  }

  // ── Create new category inline (used by Add & Edit forms) ─────
  async function createCategoryInline() {
    const name = newCatName.trim()
    if (!name) { toast.error('Enter a category name'); return }
    if (cats.some(c => c.name.toLowerCase() === name.toLowerCase())) {
      toast.error('Category already exists'); return
    }
    setNewCatSaving(true)
    try {
      const { data, error } = await supabase.from('categories').insert({ name }).select().single()
      if (error) throw error
      const fresh = [...cats, data].sort((a, b) => a.name.localeCompare(b.name))
      setCats(fresh)
      // Auto-select the new category in whichever form opened the dialog
      if (newCatModal === 'add') setForm(f => ({ ...f, category_id: data.id }))
      else if (newCatModal === 'edit') setEditProdForm(f => ({ ...f, category_id: data.id }))
      toast.success(`Category "${name}" added`)
      setNewCatModal(null); setNewCatName('')
    } catch (e) { toast.error(e.message || 'Failed to add category') }
    finally { setNewCatSaving(false) }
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
        tax_rate: form.tax_rate ? parseFloat(form.tax_rate) : null,
        discount_ineligible: form.discount_ineligible,
        return_ineligible: form.return_ineligible,
        is_stock_tracked: form.is_stock_tracked,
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
      setForm({ name: '', brand: '', category_id: '', base_unit: 'piece', base_price: '', cost_price: '', barcode: '', tax_rate: '', discount_ineligible: false, return_ineligible: false, is_stock_tracked: true })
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
        category_id:         f.category_id ? String(f.category_id) : '',
        barcode:             f.barcode || '',
        hsn_code:            f.hsn_code || '',
        tax_rate:            f.tax_rate ? String(parseFloat(f.tax_rate)) : '',
        base_price:          parseFloat(f.base_price),
        cost_price:          f.cost_price ? String(parseFloat(f.cost_price)) : '',
        discount_ineligible: !!f.discount_ineligible,
        return_ineligible: !!f.return_ineligible,
        is_stock_tracked: f.is_stock_tracked !== false,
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

  const filtered = rows.filter(p =>
    p.barcode !== 'LOOSE-ITEM-SYS' && (!looseProductId || p.id !== looseProductId)
    && (!search
      || p.name.toLowerCase().includes(search.toLowerCase())
      || p.brand?.toLowerCase().includes(search.toLowerCase())
      || p.barcode?.includes(search))
  )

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
                      {r.is_stock_tracked !== false
                        ? <Btn size="sm" variant="ghost" onClick={e => { e.stopPropagation(); setDelta(''); setAdjNote(''); setAdjModal(r) }}>Adjust</Btn>
                        : <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', background: 'var(--bg3)', padding: '4px 8px', borderRadius: 6, display: 'flex', alignItems: 'center' }}>Untracked</div>
                      }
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
                { l: 'GST %', v: detModal.tax_rate ? `${detModal.tax_rate}%` : '—' },
                { l: 'Sell Price', v: fmt(detModal.base_price) },
                { l: 'Cost Price', v: detModal.cost_price ? fmt(detModal.cost_price) : '—' },
                { l: 'On Hand', v: <span style={{ color: statusColor(detModal.stock_status), fontWeight: 900 }}>{detModal.quantity_on_hand} {detModal.base_unit}s</span> },
                { l: 'Reorder At', v: `${detModal.reorder_level} ${detModal.base_unit}s` },
                { l: 'Discount', v: detModal.discount_ineligible ? <Badge color="var(--red)">Ineligible</Badge> : <Badge color="var(--green)">Eligible</Badge> },
                { l: 'Returns', v: detModal.return_ineligible ? <Badge color="var(--red)">No Returns</Badge> : <Badge color="var(--green)">Allowed</Badge> },
                { l: 'Inventory', v: detModal.is_stock_tracked !== false ? <Badge color="var(--green)">Tracked</Badge> : <Badge color="var(--blue)">Not Tracked</Badge> },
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
                    category_id: detModal.category_id || detModal.categories?.id || '',
                    hsn_code: detModal.hsn_code || '', tax_rate: detModal.tax_rate || '',
                    base_price: detModal.base_price, cost_price: detModal.cost_price || '',
                    reorder_level: detModal.reorder_level || '',
                    discount_ineligible: !!detModal.discount_ineligible,
                    return_ineligible: !!detModal.return_ineligible,
                    is_stock_tracked: detModal.is_stock_tracked !== false,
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
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
              <Input label="Brand" value={editProdForm.brand || ''} onChange={e => setEditProdForm(f => ({ ...f, brand: e.target.value }))} />
              <div>
                <Select label="Category" value={editProdForm.category_id || ''} onChange={e => setEditProdForm(f => ({ ...f, category_id: e.target.value }))} options={catOpts} />
                <button type="button" onClick={() => { setNewCatName(''); setNewCatModal('edit') }}
                  style={{ marginTop: 4, fontSize: 11, fontWeight: 700, color: 'var(--accent)', background: 'none', border: 'none', cursor: 'pointer', padding: 0 }}>
                  + New Category
                </button>
              </div>
            </div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
              <Input label="Barcode" value={editProdForm.barcode || ''} onChange={e => setEditProdForm(f => ({ ...f, barcode: e.target.value }))} />
              <Input label="HSN Code" value={editProdForm.hsn_code || ''} onChange={e => setEditProdForm(f => ({ ...f, hsn_code: e.target.value }))} placeholder="e.g. 6205" />
            </div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr', gap: 12 }}>
              <Input label="GST Tax Rate %" type="number" min={0} max={100} step={0.5} value={editProdForm.tax_rate || ''} onChange={e => setEditProdForm(f => ({ ...f, tax_rate: e.target.value }))} placeholder="e.g. 5, 12, 18" />
            </div>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr', gap: 12 }}>
              <Input label="Selling Price ₹ *" type="number" min={0} step={0.5} value={editProdForm.base_price || ''} onChange={e => setEditProdForm(f => ({ ...f, base_price: e.target.value }))} />
              <Input label="Cost Price ₹" type="number" min={0} step={0.5} value={editProdForm.cost_price || ''} onChange={e => setEditProdForm(f => ({ ...f, cost_price: e.target.value }))} />
              <Input label="Reorder At" type="number" min={0} value={editProdForm.reorder_level || ''} onChange={e => setEditProdForm(f => ({ ...f, reorder_level: e.target.value }))} placeholder="0" />
            </div>
            <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 8 }}>
              <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Loyalty Discounts</div>
              <input type="checkbox" checked={editProdForm.discount_ineligible} onChange={e => setEditProdForm(f => ({ ...f, discount_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
            </div>
            <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 8 }}>
              <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Returns (No Refunds)</div>
              <input type="checkbox" checked={editProdForm.return_ineligible} onChange={e => setEditProdForm(f => ({ ...f, return_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
            </div>
            <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
              <div style={{ fontWeight: 700, fontSize: 14 }}>Track Inventory Stock</div>
              <input type="checkbox" checked={editProdForm.is_stock_tracked !== false} onChange={e => setEditProdForm(f => ({ ...f, is_stock_tracked: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--accent)' }} />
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
            <div>
              <Select label="Category" value={form.category_id} onChange={e => setForm(f => ({ ...f, category_id: e.target.value }))} options={catOpts} />
              <button type="button" onClick={() => { setNewCatName(''); setNewCatModal('add') }}
                style={{ marginTop: 4, fontSize: 11, fontWeight: 700, color: 'var(--accent)', background: 'none', border: 'none', cursor: 'pointer', padding: 0 }}>
                + New Category
              </button>
            </div>
          </div>
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr 1fr 1fr', gap: 12 }}>
            <Select label="Base Unit" value={form.base_unit} onChange={e => setForm(f => ({ ...f, base_unit: e.target.value }))} options={UNITS} />
            <Input label="Barcode" value={form.barcode} onChange={e => setForm(f => ({ ...f, barcode: e.target.value }))} placeholder="Scan..." />
            <Input label="HSN Code" value={form.hsn_code} onChange={e => setForm(f => ({ ...f, hsn_code: e.target.value }))} placeholder="6205" />
            <Input label="GST %" type="number" min={0} max={100} step={0.5} value={form.tax_rate} onChange={e => setForm(f => ({ ...f, tax_rate: e.target.value }))} placeholder="18" />
          </div>
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 12 }}>
            <Input label="Selling Price ₹ *" type="number" min={0} step={0.5} value={form.base_price} onChange={e => setForm(f => ({ ...f, base_price: e.target.value }))} />
            <Input label="Cost Price ₹" type="number" min={0} step={0.5} value={form.cost_price} onChange={e => setForm(f => ({ ...f, cost_price: e.target.value }))} />
          </div>
          <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 8 }}>
            <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Loyalty Discounts</div>
            <input type="checkbox" checked={form.discount_ineligible} onChange={e => setForm(f => ({ ...f, discount_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
          </div>
          <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between', marginBottom: 8 }}>
            <div style={{ fontWeight: 700, fontSize: 14 }}>Ineligible for Returns (No Refunds)</div>
            <input type="checkbox" checked={form.return_ineligible} onChange={e => setForm(f => ({ ...f, return_ineligible: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--red)' }} />
          </div>
          <div style={{ padding: '10px 14px', background: 'var(--bg3)', borderRadius: 10, display: 'flex', alignItems: 'center', justifyContent: 'space-between' }}>
            <div style={{ fontWeight: 700, fontSize: 14 }}>Track Inventory Stock</div>
            <input type="checkbox" checked={form.is_stock_tracked} onChange={e => setForm(f => ({ ...f, is_stock_tracked: e.target.checked }))} style={{ width: 20, height: 20, accentColor: 'var(--accent)' }} />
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

      {/* ── Inline New Category modal — works for both Add and Edit forms ── */}
      <Modal open={!!newCatModal} onClose={() => { setNewCatModal(null); setNewCatName('') }}
        title="New Category" width={380}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
          <div style={{ fontSize: 12, color: 'var(--text2)', fontWeight: 600 }}>
            Categories help you group products for reports and filtering. The new category will be saved to the database and appear in every category dropdown immediately.
          </div>
          <Input label="Category Name *" autoFocus value={newCatName} onChange={e => setNewCatName(e.target.value)}
            onKeyDown={e => { if (e.key === 'Enter') createCategoryInline() }}
            placeholder="e.g. Stationery, Electronics, Personal Care"
          />
          <div style={{ display: 'flex', gap: 8 }}>
            <Btn variant="ghost" onClick={() => { setNewCatModal(null); setNewCatName('') }} style={{ flex: 1 }}>Cancel</Btn>
            <Btn variant="primary" onClick={createCategoryInline} loading={newCatSaving} style={{ flex: 1 }} disabled={!newCatName.trim()}>
              + Create
            </Btn>
          </div>
        </div>
      </Modal>
    </div>
  )
}


export default Inventory
