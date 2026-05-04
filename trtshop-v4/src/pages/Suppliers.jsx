// Suppliers — Supplier management + ledger
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Modal, Badge, fmt, PageHeader, Table, Spinner, StatCard } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'
import ActionBar from '../components/ActionBar'
import { logCashMovement } from '../lib/activity'

function Suppliers() {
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

export default Suppliers
