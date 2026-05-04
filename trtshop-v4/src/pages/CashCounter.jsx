import { useEffect, useMemo, useState } from 'react'
import toast from 'react-hot-toast'
import { supabase } from '../lib/supabase'
import { useAuth } from '../store/authStore'
import { Card, Btn, PageHeader, Input, Table, Badge, fmt } from '../components/UI'

function todayDate() {
  return new Date().toISOString().split('T')[0]
}

export default function CashCounter() {
  const { user, registerName } = useAuth()

  const [loading, setLoading] = useState(true)
  const [session, setSession] = useState(null)
  const [movements, setMovements] = useState([])
  const [userMap, setUserMap] = useState({})

  const [openingCash, setOpeningCash] = useState('')
  const [actualCash, setActualCash] = useState('')
  const [closeNotes, setCloseNotes] = useState('')

  const [moveDir, setMoveDir] = useState('in')
  const [moveAmount, setMoveAmount] = useState('')
  const [moveSource, setMoveSource] = useState('manual_adjustment')
  const [moveRef, setMoveRef] = useState('')
  const [moveNote, setMoveNote] = useState('')

  const [busyOpen, setBusyOpen] = useState(false)
  const [busyClose, setBusyClose] = useState(false)
  const [busyMove, setBusyMove] = useState(false)
  const [busyOpeningUpdate, setBusyOpeningUpdate] = useState(false)
  const [busyReconcile, setBusyReconcile] = useState(false)

  useEffect(() => {
    load()
  }, [registerName])

  async function load() {
    setLoading(true)
    try {
      const { data: sessionRows, error: sessionErr } = await supabase
        .from('cash_sessions')
        .select('*')
        .eq('session_date', todayDate())
          .eq('register_name', registerName || 'Main Register')

      const current = sessionRows?.[0] || null
      setSession(current)
      setOpeningCash(current ? String(current.opening_cash || 0) : '')

      if (!current) {
        setMovements([])
        setUserMap({})
      } else {
        await loadMovements(current.id)
      }
    } catch (e) {
      toast.error(e.message || 'Failed to load cash counter')
    } finally {
      setLoading(false)
    }
  }

  async function loadMovements(sessionId) {
    const { data: moveRows, error: moveErr } = await supabase
      .from('cash_movements')
      .select('id,movement_at,created_at,direction,amount,source_type,source_id,payment_method,reference_number,details,recorded_by')
      .eq('session_id', sessionId)
      .order('created_at', { ascending: false })

    if (moveErr) throw moveErr

    const rows = moveRows || []
    setMovements(rows)

    const userIds = [...new Set(rows.map(r => r.recorded_by).filter(Boolean))]
    if (!userIds.length) {
      setUserMap({})
      return
    }

    const { data: users } = await supabase
      .from('profiles')
      .select('id,username,full_name')
      .in('id', userIds)

    const map = (users || []).reduce((acc, u) => {
      acc[u.id] = u
      return acc
    }, {})

    setUserMap(map)
  }

  const totals = useMemo(() => {
    const inAmt = movements
      .filter(m => m.direction === 'in' && m.source_type !== 'opening_balance' && (m.payment_method === 'cash' || !m.payment_method))
      .reduce((s, m) => s + parseFloat(m.amount || 0), 0)

    const outAmt = movements
      .filter(m => m.direction === 'out' && m.source_type !== 'closing_balance' && (m.payment_method === 'cash' || !m.payment_method))
      .reduce((s, m) => s + parseFloat(m.amount || 0), 0)

    const opening = parseFloat(session?.opening_cash || 0)
    const expectedNow = opening + inAmt - outAmt

    return {
      opening,
      inAmt,
      outAmt,
      expectedNow,
    }
  }, [movements, session])

  async function openSession() {
    const opening = parseFloat(openingCash || 0)
    if (opening < 0) {
      toast.error('Opening cash cannot be negative')
      return
    }

    setBusyOpen(true)
    try {
      const { error } = await supabase.rpc('get_or_open_cash_session', {
        p_user_id: user?.id || null,
        p_opening_cash: opening,
        p_register_name: registerName || 'Main Register',
      })
      if (error) throw error

      toast.success('Cash session opened')
      setOpeningCash('')
      await load()
    } catch (e) {
      toast.error(e.message || 'Failed to open session')
    } finally {
      setBusyOpen(false)
    }
  }

  async function closeSession() {
    if (!session || session.status !== 'open') {
      toast.error('No open session to close')
      return
    }

    const actual = parseFloat(actualCash || 0)
    if (actual < 0) {
      toast.error('Actual cash cannot be negative')
      return
    }

    setBusyClose(true)
    try {
      const { data, error } = await supabase.rpc('close_cash_session', {
        p_actual_cash: actual,
        p_user_id: user?.id || null,
        p_notes: closeNotes || null,
        p_register_name: registerName || 'Main Register',
      })
      if (error) throw error

      const variance = parseFloat(data?.variance || 0)
      if (variance === 0) toast.success('Session closed. Cash matched expected value.')
      else toast.success(`Session closed. Variance: ${fmt(variance)}`)

      setActualCash('')
      setCloseNotes('')
      await load()
    } catch (e) {
      toast.error(e.message || 'Failed to close session')
    } finally {
      setBusyClose(false)
    }
  }

  async function updateOpeningCash() {
    if (!session || session.status !== 'open') {
      toast.error('Open session not found')
      return
    }

    const opening = parseFloat(openingCash || 0)
    if (opening < 0) {
      toast.error('Opening cash cannot be negative')
      return
    }

    setBusyOpeningUpdate(true)
    try {
      const { error } = await supabase
        .from('cash_sessions')
        .update({ opening_cash: parseFloat(opening.toFixed(2)) })
        .eq('id', session.id)
        .eq('status', 'open')

      if (error) throw error

      // Also sync the movement row if it exists so the audit trail matches the card
      await supabase
        .from('cash_movements')
        .update({ amount: parseFloat(opening.toFixed(2)) })
        .eq('session_id', session.id)
        .eq('source_type', 'opening_balance')

      toast.success('Opening cash updated')
      await load()
    } catch (e) {
      toast.error(e.message || 'Failed to update opening cash')
    } finally {
      setBusyOpeningUpdate(false)
    }
  }

  async function addManualMovement() {
    if (!session || session.status !== 'open') {
      toast.error('Open a cash session first')
      return
    }

    const amount = parseFloat(moveAmount || 0)
    if (!(amount > 0)) {
      toast.error('Enter a valid amount')
      return
    }

    setBusyMove(true)
    try {
      const { error } = await supabase.rpc('record_cash_movement', {
        p_amount: amount,
        p_direction: moveDir,
        p_source_type: moveSource || 'manual_adjustment',
        p_source_id: null,
        p_user_id: user?.id || null,
        p_payment_method: 'cash',
        p_reference: moveRef || null,
        p_register_name: registerName || 'Main Register',
        p_meta: {
          note: moveNote || null,
          manual: true,
        },
      })
      if (error) throw error

      toast.success('Movement recorded')
      setMoveAmount('')
      setMoveRef('')
      setMoveNote('')
      await loadMovements(session.id)
    } catch (e) {
      toast.error(e.message || 'Failed to record movement')
    } finally {
      setBusyMove(false)
    }
  }

  async function reconcileBillCashForToday() {
    if (!session || session.status !== 'open') {
      toast.error('Open cash session first')
      return
    }

    setBusyReconcile(true)
    try {
      const { data: bills, error: billErr } = await supabase
        .from('bills')
        .select('id,bill_number,status,bill_date')
        .eq('bill_date', todayDate())

      if (billErr) throw billErr

      const billIds = (bills || []).map(b => b.id)
      if (!billIds.length) {
        toast.success('No bills found for today')
        return
      }

      const { data: pays, error: payErr } = await supabase
        .from('payments')
        .select('bill_id,method')
        .in('bill_id', billIds)

      if (payErr) throw payErr

      const { data: cmRows, error: cmErr } = await supabase
        .from('cash_movements')
        .select('source_id,direction,amount,source_type')
        .eq('session_id', session.id)
        .in('source_type', ['bill_sale', 'bill_cancel_refund', 'bill_restore_reinstate'])
        .in('source_id', billIds)

      if (cmErr) throw cmErr

      const payByBill = {}
      for (const p of pays || []) {
        if (!payByBill[p.bill_id]) payByBill[p.bill_id] = p.method
      }

      const netByBill = {}
      for (const row of cmRows || []) {
        const id = row.source_id
        const amt = parseFloat(row.amount || 0)
        const signed = row.direction === 'in' ? amt : -amt
        netByBill[id] = (netByBill[id] || 0) + signed
      }

      let fixCount = 0
      for (const b of bills || []) {
        if (payByBill[b.id] !== 'cash') continue
        const net = parseFloat(netByBill[b.id] || 0)

        // Cancelled cash bill should end with net 0 for bill-related cash movements.
        if (b.status === 'cancelled' && net > 0) {
          const { error } = await supabase.rpc('record_cash_movement', {
            p_amount: parseFloat(net.toFixed(2)),
            p_direction: 'out',
            p_source_type: 'bill_cancel_refund',
            p_source_id: b.id,
            p_user_id: user?.id || null,
            p_payment_method: 'cash',
            p_reference: b.bill_number,
            p_register_name: registerName || 'Main Register',
            p_meta: {
              reason: 'Backfill missing cancel reversal',
              bill_number: b.bill_number,
              net_before: parseFloat(net.toFixed(2)),
            },
          })
          if (!error) fixCount += 1
        }

        // Active/restored cash bill should not have negative net.
        if (b.status !== 'cancelled' && net < 0) {
          const amount = Math.abs(net)
          const { error } = await supabase.rpc('record_cash_movement', {
            p_amount: parseFloat(amount.toFixed(2)),
            p_direction: 'in',
            p_source_type: 'bill_restore_reinstate',
            p_source_id: b.id,
            p_user_id: user?.id || null,
            p_payment_method: 'cash',
            p_reference: b.bill_number,
            p_register_name: registerName || 'Main Register',
            p_meta: {
              reason: 'Backfill missing restore reinstate',
              bill_number: b.bill_number,
              net_before: parseFloat(net.toFixed(2)),
            },
          })
          if (!error) fixCount += 1
        }
      }

      if (fixCount > 0) toast.success(`Reconciled ${fixCount} bill cash movement(s)`)
      else toast.success('No bill cash mismatches found for today')

      await load()
    } catch (e) {
      toast.error(e.message || 'Reconciliation failed')
    } finally {
      setBusyReconcile(false)
    }
  }

  const isOpen = session?.status === 'open'

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader
        title={`Cash Counter - ${registerName || 'Main Register'}`}
        sub="Daily opening, movement tracking, and closing reconciliation"
        actions={
          <>
            <Btn onClick={reconcileBillCashForToday} variant="outline" size="sm" loading={busyReconcile}>Reconcile Bills</Btn>
            <Btn onClick={load} variant="ghost" size="sm">Refresh</Btn>
          </>
        }
      />

      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4, minmax(180px,1fr))', gap: 12, marginBottom: 18 }}>
        <Card style={{ padding: 14 }}>
          <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase' }}>Opening</div>
          <div style={{ fontSize: 24, fontWeight: 900, fontFamily: 'var(--mono)', color: 'var(--ink)' }}>{fmt(totals.opening)}</div>
        </Card>
        <Card style={{ padding: 14 }}>
          <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase' }}>Cash In</div>
          <div style={{ fontSize: 24, fontWeight: 900, fontFamily: 'var(--mono)', color: 'var(--green)' }}>{fmt(totals.inAmt)}</div>
        </Card>
        <Card style={{ padding: 14 }}>
          <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase' }}>Cash Out</div>
          <div style={{ fontSize: 24, fontWeight: 900, fontFamily: 'var(--mono)', color: 'var(--red)' }}>{fmt(totals.outAmt)}</div>
        </Card>
        <Card style={{ padding: 14 }}>
          <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase' }}>Expected Close</div>
          <div style={{ fontSize: 24, fontWeight: 900, fontFamily: 'var(--mono)', color: 'var(--accent)' }}>{fmt(totals.expectedNow)}</div>
        </Card>
      </div>

      <Card style={{ padding: 16, marginBottom: 16 }}>
        <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 14 }}>
          <div style={{ fontWeight: 800 }}>
            Session Status: {session ? (
              isOpen ? <Badge color="var(--green)">Open</Badge> : <Badge color="var(--red)">Closed</Badge>
            ) : (
              <Badge color="var(--text2)">Not Started</Badge>
            )}
          </div>
          <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 700 }}>
            Date: {todayDate()}
          </div>
        </div>

        {!session && (
          <div style={{ display: 'flex', gap: 10, alignItems: 'end', flexWrap: 'wrap' }}>
            <div style={{ minWidth: 220 }}>
              <Input label="Opening Cash" type="number" min={0} step="0.01" value={openingCash} onChange={e => setOpeningCash(e.target.value)} />
            </div>
            <Btn onClick={openSession} variant="success" loading={busyOpen}>Open Session</Btn>
          </div>
        )}

        {session && isOpen && (
          <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr auto', gap: 10, alignItems: 'end' }}>
            <div style={{ display: 'grid', gridTemplateColumns: '1fr auto', gap: 8, alignItems: 'end' }}>
              <Input label="Opening Cash" type="number" min={0} step="0.01" value={openingCash} onChange={e => setOpeningCash(e.target.value)} />
              <Btn onClick={updateOpeningCash} variant="ghost" loading={busyOpeningUpdate}>Set Opening</Btn>
            </div>
            <Input label="Actual Closing Cash" type="number" min={0} step="0.01" value={actualCash} onChange={e => setActualCash(e.target.value)} />
            <div style={{ display: 'grid', gridTemplateColumns: '1fr auto', gap: 8, alignItems: 'end' }}>
              <Input label="Notes" value={closeNotes} onChange={e => setCloseNotes(e.target.value)} placeholder="Optional reconciliation notes" />
              <Btn onClick={closeSession} variant="danger" loading={busyClose}>Close Session</Btn>
            </div>
          </div>
        )}

        {session && !isOpen && (
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(3,minmax(180px,1fr))', gap: 10 }}>
            <div>
              <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase' }}>Expected</div>
              <div style={{ fontWeight: 800, fontFamily: 'var(--mono)' }}>{fmt(session.expected_closing_cash)}</div>
            </div>
            <div>
              <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase' }}>Actual</div>
              <div style={{ fontWeight: 800, fontFamily: 'var(--mono)' }}>{fmt(session.actual_closing_cash)}</div>
            </div>
            <div>
              <div style={{ fontSize: 11, color: 'var(--text3)', fontWeight: 700, textTransform: 'uppercase' }}>Variance</div>
              <div style={{ fontWeight: 800, fontFamily: 'var(--mono)', color: parseFloat(session.variance || 0) === 0 ? 'var(--green)' : 'var(--amber)' }}>{fmt(session.variance)}</div>
            </div>
          </div>
        )}
      </Card>

      <Card style={{ padding: 16, marginBottom: 16 }}>
        <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 10 }}>
          <div style={{ fontWeight: 800 }}>Cash Adjustments (Expenses / Drops / Top-ups)</div>
          <div style={{ display: 'flex', gap: 8 }}>
            <Btn size="sm" onClick={() => { setMoveDir('out'); setMoveSource('payout'); setMoveNote(''); }} variant="outline" style={{ borderColor: 'var(--red)', color: 'var(--red)' }}>Payout/Expense Trigger</Btn>
            <Btn size="sm" onClick={() => { setMoveDir('in'); setMoveSource('top_up'); setMoveNote(''); }} variant="outline" style={{ borderColor: 'var(--green)', color: 'var(--green)' }}>Top-up Trigger</Btn>
          </div>
        </div>
        <div style={{ display: 'grid', gridTemplateColumns: '120px 150px 1fr 180px 1fr auto', gap: 8, alignItems: 'end' }}>
          <div>
            <label style={{ fontSize: 12, fontWeight: 700, color: 'var(--text2)', textTransform: 'uppercase' }}>Direction</label>
            <select value={moveDir} onChange={e => setMoveDir(e.target.value)} style={{ width: '100%', marginTop: 5, padding: '10px 12px', borderRadius: 10, border: '2px solid var(--border)', background: 'var(--bg)', fontWeight: 700 }}>
              <option value="in">IN</option>
              <option value="out">OUT</option>
            </select>
          </div>
          <Input label="Amount" type="number" min={0} step="0.01" value={moveAmount} onChange={e => setMoveAmount(e.target.value)} />
          <Input label="Source Type" value={moveSource} onChange={e => setMoveSource(e.target.value)} placeholder="manual_adjustment" />
          <Input label="Reference" value={moveRef} onChange={e => setMoveRef(e.target.value)} placeholder="Optional ref" />
          <Input label="Note" value={moveNote} onChange={e => setMoveNote(e.target.value)} placeholder="Reason" />
          <Btn onClick={addManualMovement} loading={busyMove}>Add</Btn>
        </div>
      </Card>

      <Card>
        <div style={{ padding: '14px 16px', borderBottom: '2px solid var(--border)', fontWeight: 800 }}>
          Cash Movements ({movements.length})
        </div>
        <Table
          loading={loading}
          rows={movements}
          emptyMsg="No cash movements yet"
          columns={[
            {
              key: 'time',
              label: 'Time',
              nowrap: true,
              render: r => new Date(r.movement_at || r.created_at).toLocaleString('en-IN', { dateStyle: 'medium', timeStyle: 'short' }),
            },
            {
              key: 'direction',
              label: 'Direction',
              render: r => r.direction === 'in'
                ? <Badge color="var(--green)">IN</Badge>
                : <Badge color="var(--red)">OUT</Badge>,
            },
            {
              key: 'source_type',
              label: 'Source',
              render: r => String(r.source_type || 'manual').replaceAll('_', ' '),
            },
            {
              key: 'reference_number',
              label: 'Reference',
              dim: true,
              render: r => r.reference_number || '-',
            },
            {
              key: 'payment_method',
              label: 'Method',
              dim: true,
              render: r => (r.payment_method || 'cash').toUpperCase(),
            },
            {
              key: 'recorded_by',
              label: 'By',
              dim: true,
              render: r => userMap[r.recorded_by]?.full_name || userMap[r.recorded_by]?.username || 'System',
            },
            {
              key: 'amount',
              label: 'Amount',
              right: true,
              mono: true,
              bold: true,
              render: r => {
                const val = parseFloat(r.amount || 0)
                return (
                  <span style={{ color: r.direction === 'in' ? 'var(--green)' : 'var(--red)', fontWeight: 900 }}>
                    {r.direction === 'in' ? '+' : '-'} {fmt(val)}
                  </span>
                )
              },
            },
          ]}
        />
      </Card>
    </div>
  )
}
