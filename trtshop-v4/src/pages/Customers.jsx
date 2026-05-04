// Customers — Customer management
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Modal, Badge, fmt, PageHeader, Table, Spinner, StatCard } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'
import ActionBar from '../components/ActionBar'
import { logActivity } from '../lib/activity'

function Customers() {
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
  const [promoForm, setPromoForm] = useState({ is_active: true, threshold_amount: 5000, discount_percent: 5, points_earn_rate: 5, points_expiry_days: 90, thermal_printer_name: '' })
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
            <Input label="Instant Discount % (Instant Disc mode)" type="number" min={0} max={100} value={promoForm.discount_percent} onChange={e => setPromoForm(f => ({ ...f, discount_percent: e.target.value }))} />
            <Input label="Earn Points Rate % (Earn mode)" type="number" min={0} max={100} value={promoForm.points_earn_rate ?? promoForm.discount_percent} onChange={e => setPromoForm(f => ({ ...f, points_earn_rate: e.target.value }))} />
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

export default Customers
