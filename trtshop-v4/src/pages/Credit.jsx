// Credit — Credit system and settlements
import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Btn, Input, Modal, fmt, PageHeader, Table, Spinner, StatCard } from '../components/UI'
import toast from 'react-hot-toast'
import { useAuth } from '../store/authStore'
import { logCashMovement } from '../lib/activity'

function Credit() {
  const { user, registerName } = useAuth()
  const [customers, setCustomers] = useState([])
  const [ledger, setLedger] = useState([])
  const [loading, setLoading] = useState(true)
  const [amount, setAmount] = useState('')
  const [notes, setNotes] = useState('')
  const [saving, setSaving] = useState(false)
  const [custBills, setCustBills] = useState([])
  const [selectedCust, setSelectedCust] = useState(null)
  const [payModal, setPayModal] = useState(null)
  const [adjustModal, setAdjustModal] = useState(null)
  const [adjustType, setAdjustType] = useState('remove_credit')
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
  const [menuOpen, setMenuOpen] = useState(false)
  const [adjustLinkCash, setAdjustLinkCash] = useState(false)

  useEffect(() => { load() }, [dateFrom, dateTo])

  async function load() {
    setLoading(true)
    const [c, l] = await Promise.all([
      supabase.from('customers').select('*').neq('id', 1).or('credit_limit.gt.0,balance.neq.0').order('name'),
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
            registerName: registerName || 'Main Register',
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
            registerName: registerName || 'Main Register',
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

  async function saveAdjust() {
    const amt = parseFloat(amount)
    if (!amt || amt <= 0) { toast.error('Enter valid amount'); return }
    setSaving(true)
    try {
      const { error } = await supabase.rpc('manual_credit_adjustment', {
        p_customer_id: adjustModal.id,
        p_amount:      amt,
        p_entry_type:  adjustType,
        p_notes:       notes || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      if (adjustLinkCash) {
        try {
          await logCashMovement({
            amount:        parseFloat(amt.toFixed(2)),
            direction:     adjustType === 'remove_credit' ? 'out' : 'in',
            sourceType:    'manual_credit_adjustment',
            sourceId:      adjustModal.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            registerName: registerName || 'Main Register',
            reference:     'Ledger Adjustment',
            meta: {
              customer_id:   adjustModal.id,
              customer_name: adjustModal.name,
              reason:        notes || null,
              entry_type:    adjustType,
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success('Credit adjusted successfully')
      setAdjustModal(null); setAmount(''); setNotes(''); setAdjustLinkCash(false);
      load()
      if (selectedCust && selectedCust.id === adjustModal.id) {
        const { data: cust } = await supabase.from('customers').select('*').eq('id', selectedCust.id).single()
        setSelectedCust(cust || selectedCust)
      }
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
    <div className="fade-up" style={{ display: 'flex', flexDirection: 'column', height: 'calc(100vh - 64px)', overflow: 'hidden' }}>
      
      {/* ── HEADER & SEARCH ── */}
      <div style={{ padding: '16px 24px', borderBottom: '1px solid var(--border)', background: 'var(--bg2)', display: 'flex', justifyContent: 'space-between', alignItems: 'center', flexShrink: 0 }}>
        <div style={{ display: 'flex', alignItems: 'center', gap: 16 }}>
          <Btn variant="ghost" onClick={() => setMenuOpen(true)}>☰ Customers</Btn>
          <h1 style={{ fontSize: '1.25rem', fontWeight: 600, margin: 0, color: 'var(--text)', whiteSpace: 'nowrap' }}>
            {selectedCust ? `${selectedCust.name}'s Ledger` : 'All Ledger Activity'}
          </h1>
        </div>
        
        {/* Search SearchBox middle-right */}
        <div style={{ display: 'flex', gap: 16, alignItems: 'center', flex: 1, maxWidth: 400, marginLeft: 24, position: 'relative' }}>
          <span style={{ position: 'absolute', left: 12, top: '50%', transform: 'translateY(-50%)', opacity: 0.5 }}>🔍</span>
          <input
            value={search}
            onChange={e => setSearch(e.target.value)}
            placeholder="Search customers to view ledger..."
            onFocus={() => setMenuOpen(true)}
            style={{ width: '100%', padding: '8px 12px 8px 34px', background: 'var(--bg)', border: '1px solid var(--border)', borderRadius: 'var(--r)', fontSize: '0.875rem', outline: 'none', color: 'var(--text)' }}
          />
        </div>

        {/* Date Filter */}
        <div style={{ display: 'flex', gap: 12, alignItems: 'center', marginLeft: 16 }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: 8, background: 'var(--bg)', padding: '6px 12px', borderRadius: 'var(--r)', border: '1px solid var(--border)' }}>
             <span style={{ fontSize: '0.75rem', fontWeight: 600, color: 'var(--text3)' }}>FROM</span>
             <input type="date" value={dateFrom} onChange={e => setDateFrom(e.target.value)} style={{ border: 'none', background: 'none', fontSize: '0.875rem', fontWeight: 500, outline: 'none', color: 'var(--text)' }} />
             <span style={{ fontSize: '0.75rem', fontWeight: 600, color: 'var(--text3)', marginLeft: 8 }}>TO</span>
             <input type="date" value={dateTo} onChange={e => setDateTo(e.target.value)} style={{ border: 'none', background: 'none', fontSize: '0.875rem', fontWeight: 500, outline: 'none', color: 'var(--text)' }} />
          </div>
        </div>
      </div>

      <div style={{ flex: 1, display: 'flex', overflow: 'hidden', position: 'relative' }}>
          
        {/* ── MAIN CONTENT ── */}
        <div style={{ flex: 1, overflowY: 'auto', padding: '24px', background: 'var(--bg)', display: 'flex', flexDirection: 'column', gap: 24 }}>
          
          {/* Top Stats Spread out */}
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3, 1fr)', gap: 16 }}>
            <StatCard label="- Total Dues (Out)" value={fmt(moneyOut)} color="var(--amber)" icon="💸" />
            <StatCard label="+ Total Paid (In)" value={fmt(moneyIn)} color="var(--green)" icon="💰" />
            <StatCard label="Net Flow" value={`${moneyIn - moneyOut >= 0 ? '+' : '-'} ${fmt(Math.abs(moneyIn - moneyOut))}`} color={moneyIn - moneyOut >= 0 ? 'var(--green)' : 'var(--red)'} icon={moneyIn - moneyOut >= 0 ? '📈' : '📉'} />
          </div>

          {/* Quick Actions / Active Customer View */}
          {selectedCust && (
            <Card className="slide-in" style={{ padding: '20px 24px', background: 'var(--bg2)' }}>
              <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 24 }}>
                <div>
                  <h2 style={{ fontSize: '1.25rem', fontWeight: 600, marginBottom: 6, display: 'flex', alignItems: 'center', gap: 10 }}>
                    {selectedCust.name}
                    <span style={{ fontSize: '0.8125rem', fontWeight: 500, color: 'var(--text3)', padding: '2px 8px', background: 'var(--bg)', borderRadius: 12, border: '1px solid var(--border)' }}>{selectedCust.phone || 'No Phone'}</span>
                  </h2>
                  <div style={{ fontSize: '0.875rem', color: 'var(--text2)', display: 'flex', gap: 16 }}>
                    <div>Current Balance: <span style={{ fontWeight: 600, marginLeft: 4, fontFamily: 'var(--mono)', color: selectedCust.balance > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(selectedCust.balance)}</span></div>
                    <div>Credit Limit: <span style={{ fontWeight: 600, marginLeft: 4, fontFamily: 'var(--mono)' }}>{fmt(selectedCust.credit_limit)}</span></div>
                  </div>
                </div>
                <div style={{ display: 'flex', gap: 12 }}>
                  <Btn variant="soft" onClick={() => { setAdjustModal(selectedCust); setAmount(''); setNotes(''); setAdjustLinkCash(false); }}>⚙️ Adjust Account</Btn>
                  <Btn variant="success" onClick={() => setPayModal(selectedCust)}>💳 Record Direct Payment</Btn>
                </div>
              </div>
              
              <div style={{ borderTop: '1px solid var(--border)', paddingTop: 16 }}>
                <h3 style={{ fontSize: '0.875rem', fontWeight: 600, color: 'var(--text2)', marginBottom: 12 }}>Unpaid Bills</h3>
                <Table
                  columns={[
                    { key: 'bill_number', label: 'Bill No.', mono: true },
                    { key: 'bill_date', label: 'Date', dim: true },
                    { key: 'total', label: 'Bill Total', right: true, mono: true, dim: true, render: r => fmt(r.total_amount) },
                    { key: 'credit', label: 'Credit Due', right: true, mono: true, render: r => {
                      const cp = r.payments?.filter(p => p.method === 'credit').reduce((s, p) => s + parseFloat(p.amount || 0), 0) || parseFloat(r.total_amount)
                      return <span style={{ color: 'var(--amber)' }}>{fmt(cp)}</span>
                    }},
                    {
                      key: 'actions', label: '', render: r => (
                        <Btn size="sm" variant="outline" loading={saving} onClick={() => setConfirmClear(r)}>Mark Paid</Btn>
                      )
                    }
                  ]}
                  rows={custBills}
                  emptyMsg="No unpaid bills for this customer"
                />
              </div>
            </Card>
          )}

          <Card style={{ flex: 1, display: 'flex', flexDirection: 'column', background: 'var(--bg2)' }}>
            <div style={{ padding: '16px 20px', borderBottom: '1px solid var(--border)', fontWeight: 500, fontSize: '1rem', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
              <span>Recent Filtered Entries</span>
              <span style={{ color: 'var(--text3)', fontSize: '0.8125rem' }}>{displayLedger.length} records</span>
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
                      borderRadius: 'var(--r)', border: `1px solid ${r.entry_type === 'debit' ? 'rgba(180,83,9,0.2)' : 'rgba(22,163,74,0.2)'}`,
                      padding: '2px 8px', fontSize: '0.7rem', fontWeight: 600, textTransform: 'uppercase'
                    }}>
                      {r.entry_type === 'debit' ? '↑ Due' : '↓ Pay'}
                    </span>
                  )
                },
                {
                  key: 'amount', label: 'Amount', right: true, mono: true, render: r => (
                    <span style={{ color: r.entry_type === 'debit' ? 'var(--amber)' : 'var(--green)' }}>
                      {r.entry_type === 'debit' ? '-' : '+'} {fmt(r.amount)}
                    </span>
                  )
                },
                { key: 'balance', label: 'Bal. After', right: true, mono: true, render: r => <span style={{ color: r.balance_after > 0 ? 'var(--red)' : 'var(--green)' }}>{fmt(r.balance_after)}</span> },
                {
                  key: 'notes', label: 'Notes', dim: true, render: r => (
                    <span style={{ color: r.notes?.includes('[CANCELLED]') ? 'var(--red)' : r.notes?.includes('[REVERSED]') ? 'var(--blue)' : 'inherit', fontWeight: r.notes?.includes('[') ? 500 : 400 }}>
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

        </div>

        {/* ── DRAWER / HAMBURGER MENU ── */}
        {menuOpen && (
           <div style={{ position: 'absolute', inset: 0, zIndex: 100 }}>
             <div style={{ position: 'absolute', inset: 0, background: 'rgba(20,19,17,0.3)', backdropFilter: 'blur(2px)' }} onClick={() => setMenuOpen(false)} />
             <div className="slide-in" style={{ position: 'absolute', width: 340, left: 0, top: 0, bottom: 0, background: 'var(--bg2)', borderRight: '1px solid var(--border)', display: 'flex', flexDirection: 'column', boxShadow: 'var(--shadow-lg)' }}>
               <div style={{ padding: '20px 24px', borderBottom: '1px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                 <div style={{ fontSize: '1.125rem', fontWeight: 600, color: 'var(--text)' }}>Credit Customers</div>
                 <Btn variant="ghost" size="sm" onClick={() => setMenuOpen(false)}>✕</Btn>
               </div>
               
               <div style={{ flex: 1, overflowY: 'auto', padding: '16px' }}>
                  {filteredCustomers.length === 0 && !loading && <div style={{ textAlign: 'center', padding: '40px 0', color: 'var(--text3)', fontSize: '0.875rem' }}>No customers found</div>}
                  {filteredCustomers.map(c => (
                    <div key={c.id}
                      onClick={() => { openCust(c); setMenuOpen(false); }}
                      style={{
                        padding: '12px 16px', borderRadius: 'var(--r)', cursor: 'pointer', marginBottom: 8,
                        background: selectedCust?.id === c.id ? 'var(--bg3)' : 'var(--bg)',
                        border: '1px solid var(--border)',
                        transition: 'border-color 0.15s, transform 0.15s'
                      }}
                      onMouseEnter={e => { if (selectedCust?.id !== c.id) { e.currentTarget.style.borderColor = 'var(--accent)'; e.currentTarget.style.transform = 'translateY(-1px)' } }}
                      onMouseLeave={e => { if (selectedCust?.id !== c.id) { e.currentTarget.style.borderColor = 'var(--border)'; e.currentTarget.style.transform = 'none' } }}
                    >
                      <div style={{ fontWeight: 500, fontSize: '0.875rem', color: 'var(--text)', marginBottom: 4 }}>{c.name}</div>
                      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
                        <span style={{ fontSize: '0.75rem', color: 'var(--text3)' }}>{c.phone || 'No phone'}</span>
                        <span style={{ fontFamily: 'var(--mono)', fontSize: '0.875rem', fontWeight: 500, color: c.balance > 0 ? 'var(--red)' : 'var(--green)' }}>
                          {fmt(c.balance)}
                        </span>
                      </div>
                    </div>
                  ))}
                  {loading && <div style={{ padding: 20, textAlign: 'center' }}><Spinner /></div>}
               </div>

               <div style={{ padding: '16px 24px', borderTop: '1px solid var(--border)', background: 'var(--bg)' }}>
                 <Btn variant="outline" style={{ width: '100%' }} onClick={() => { setMenuOpen(false); setSelectedCust(null); setCustBills([]); }}>View All Ledgers</Btn>
               </div>
             </div>
           </div>
        )}

      </div>
      
      {/* ── FOOTER ── */}
      <div style={{ borderTop: '1px solid var(--border)', background: 'var(--bg2)', padding: '12px 24px', display: 'flex', justifyContent: 'flex-end', alignItems: 'center', flexShrink: 0 }}>
         <div style={{ fontSize: '0.875rem', color: 'var(--text2)', fontWeight: 500 }}>
           Total Global Outstanding Dues: 
           <span style={{ fontFamily: 'var(--mono)', fontSize: '1.125rem', fontWeight: 500, color: 'var(--text)', marginLeft: 12 }}>
             {fmt(totalOutstanding)}
           </span>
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

      <Modal open={!!adjustModal} onClose={() => { setAdjustModal(null); setAmount(''); setNotes(''); setAdjustLinkCash(false); }} title={`Adjust Balance — ${adjustModal?.name}`} width={460}>
        {adjustModal && (
          <div>
            <div style={{ background: 'var(--bg3)', borderRadius: 12, padding: '14px 18px', marginBottom: 20, display: 'flex', justifyContent: 'space-between' }}>
              <span style={{ color: 'var(--text2)', fontWeight: 700 }}>Current Balance</span>
              <span style={{ fontFamily: 'var(--mono)', fontWeight: 900, fontSize: 22, color: adjustModal.balance > 0 ? 'var(--red)' : 'var(--green)' }}>
                {fmt(adjustModal.balance)}
              </span>
            </div>
            
            <div style={{ display: 'grid', gridTemplateColumns: 'repeat(2,1fr)', gap: 8, marginBottom: 16 }}>
              <button onClick={() => setAdjustType('remove_credit')} style={{ padding: '12px', borderRadius: 10, cursor: 'pointer', border: `2px solid ${adjustType === 'remove_credit' ? 'var(--red)' : 'var(--border)'}`, background: adjustType === 'remove_credit' ? 'var(--red-bg)' : 'var(--bg)', fontWeight: 700, color: adjustType === 'remove_credit' ? 'var(--red)' : 'var(--text2)' }}>
                ↑ Debit (Remove Credit)
              </button>
              <button onClick={() => setAdjustType('give_credit')} style={{ padding: '12px', borderRadius: 10, cursor: 'pointer', border: `2px solid ${adjustType === 'give_credit' ? 'var(--green)' : 'var(--border)'}`, background: adjustType === 'give_credit' ? 'var(--green-bg)' : 'var(--bg)', fontWeight: 700, color: adjustType === 'give_credit' ? 'var(--green)' : 'var(--text2)' }}>
                ↓ Credit (Give Credit)
              </button>
            </div>
            
            <Input label="Amount ₹" type="number" min={1} value={amount} onChange={e => setAmount(e.target.value)} style={{ marginBottom: 12 }} autoFocus />
              <Input label="Reason / Remarks *" value={notes} onChange={e => setNotes(e.target.value)} placeholder="e.g. Refunded to cash instead of store credit" style={{ marginBottom: 12 }} />
              
              <label style={{ display: 'flex', alignItems: 'center', gap: 8, cursor: 'pointer', marginBottom: 20, padding: 12, background: 'var(--bg2)', borderRadius: 8, border: '1px solid var(--border)' }}>
                <input type="checkbox" checked={adjustLinkCash} onChange={e => setAdjustLinkCash(e.target.checked)} style={{ width: 18, height: 18 }} />
                <div>
                  <div style={{ fontWeight: 700, fontSize: 14 }}>Link to Cash Drawer</div>
                  <div style={{ fontSize: 12, color: 'var(--text3)' }}>
                    {adjustType === 'remove_credit' 
                      ? 'Will record Cash OUT (payout) in Cash Counter' 
                      : 'Will record Cash IN (receive) from Cash Counter'}
                  </div>
                </div>
              </label>

            <Btn onClick={saveAdjust} variant="primary" size="lg" style={{ width: '100%' }} loading={saving} disabled={!amount || !notes}>Apply Adjustment</Btn>
          </div>
        )}
      </Modal>
    </div>
  )
}

// ── REPORTS ────────────────────────────────────────────────────

export default Credit
