import { useState, useEffect } from 'react'
import { useNavigate } from 'react-router-dom'
import { AreaChart, Area, XAxis, YAxis, Tooltip, ResponsiveContainer } from 'recharts'
import { supabase } from '../lib/supabase'
import { Card, StatCard, fmt, PageHeader, Spinner } from '../components/UI'
import toast from 'react-hot-toast'

export default function Dashboard() {
  const nav = useNavigate()
  const [loading, setLoading] = useState(true)
  const [stats, setStats] = useState({ todayRevenue: 0, todayBills: 0, credit: 0, lowStock: 0 })
  const [chartData, setChartData] = useState([])
  const [recentBills, setRecentBills] = useState([])
  const [lowStockItems, setLowStockItems] = useState([])

  useEffect(() => {
    loadDashboard()
  }, [])

  async function loadDashboard() {
    setLoading(true)
    const today = new Date().toISOString().split('T')[0]

    const [billsRes, stockRes, creditRes, chartRes] = await Promise.all([
      supabase.from('bills').select('id,bill_number,bill_date,total_amount,customer_id,status').order('created_at', { ascending: false }).limit(8),
      supabase.from('v_current_stock').select('*').in('stock_status', ['low','out']).limit(6),
      supabase.from('customers').select('balance').neq('id', 1),
      supabase.from('v_daily_sales').select('*').limit(14),
    ])

    // Check for errors
    const errors = [billsRes, stockRes, creditRes, chartRes].filter(r => r.error)
    if (errors.length) {
      toast.error(`Dashboard: ${errors.map(e => e.error.message).join(', ')}`, { duration: 5000 })
    }

    const bills = billsRes.data || []
    // D-01 FIX: only count 'paid' bills in revenue — matches Bills.jsx and v_daily_sales
    const todayBills = bills.filter(b => b.bill_date === today && b.status !== 'cancelled')
    const todayPaidBills = todayBills.filter(b => b.status === 'paid')
    const todayRevenue = todayPaidBills.reduce((s, b) => s + parseFloat(b.total_amount || 0), 0)
    const totalCredit = (creditRes.data || []).reduce((s, c) => s + parseFloat(c.balance || 0), 0)

    const chart = (chartRes.data || []).map(r => ({
      label: new Date(r.bill_date).toLocaleDateString('en-IN', { day: '2-digit', month: 'short' }),
      revenue: parseFloat(r.total_revenue || 0),
    })).reverse()

    setStats({ todayRevenue, todayBills: todayBills.length, todayPaid: todayPaidBills.length, todayUnpaid: todayBills.filter(b => b.status === 'unpaid').length, credit: totalCredit, lowStock: (stockRes.data || []).length })
    setRecentBills(bills.slice(0, 6))
    setLowStockItems(stockRes.data || [])
    setChartData(chart)
    setLoading(false)
  }

  if (loading) return <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'center', height: '60vh' }}><Spinner size={36} /></div>

  return (
    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader
        title="Dashboard"
        sub={new Date().toLocaleDateString('en-IN', { weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' })}
        actions={
          <button onClick={() => nav('/billing')} style={{
            background: 'var(--accent)', color: '#fff', border: 'none',
            borderRadius: 12, padding: '12px 24px', cursor: 'pointer',
            fontFamily: 'var(--font)', fontWeight: 900, fontSize: 16,
          }}>⊕ New Bill</button>
        }
      />

      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 24 }}>
        <StatCard label="Today's Revenue" value={fmt(stats.todayRevenue)} icon="₹" color="var(--accent)" sub={`${stats.todayPaid} paid bills`} />
        <StatCard label="Bills Today" value={stats.todayBills} icon="🧾" color="var(--blue)" sub={stats.todayUnpaid > 0 ? `${stats.todayUnpaid} unpaid` : undefined} />
        <StatCard label="Credit Due" value={fmt(stats.credit)} icon="⚠️" color="var(--amber)" />
        <StatCard label="Low Stock" value={stats.lowStock} icon="📦" color="var(--red)" sub="items need restocking" />
      </div>

      <div style={{ display: 'grid', gridTemplateColumns: '1fr 300px', gap: 20, marginBottom: 20 }}>
        <Card style={{ padding: '20px 24px' }}>
          <div style={{ fontWeight: 800, fontSize: 16, marginBottom: 4 }}>Sales — Last 14 Days</div>
          <div style={{ fontSize: 12, color: 'var(--text3)', fontWeight: 600, marginBottom: 16 }}>Daily revenue</div>
          {chartData.length === 0
            ? <div style={{ height: 200, display: 'flex', alignItems: 'center', justifyContent: 'center', color: 'var(--text3)', fontWeight: 600 }}>No sales data yet</div>
            : <ResponsiveContainer width="100%" height={200}>
                <AreaChart data={chartData}>
                  <defs>
                    <linearGradient id="g" x1="0" y1="0" x2="0" y2="1">
                      <stop offset="5%" stopColor="var(--accent)" stopOpacity={0.25} />
                      <stop offset="95%" stopColor="var(--accent)" stopOpacity={0} />
                    </linearGradient>
                  </defs>
                  <XAxis dataKey="label" tick={{ fill: 'var(--text3)', fontSize: 11, fontWeight: 600 }} axisLine={false} tickLine={false} />
                  <YAxis tick={{ fill: 'var(--text3)', fontSize: 11 }} axisLine={false} tickLine={false} tickFormatter={v => '₹' + v} />
                  <Tooltip contentStyle={{ background: 'var(--bg2)', border: '2px solid var(--border)', borderRadius: 10, fontSize: 13, fontWeight: 700 }} formatter={v => [fmt(v), 'Revenue']} />
                  <Area type="monotone" dataKey="revenue" stroke="var(--accent)" strokeWidth={2.5} fill="url(#g)" />
                </AreaChart>
              </ResponsiveContainer>
          }
        </Card>

        <div style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          {/* Quick actions */}
          <Card style={{ padding: '16px 18px' }}>
            <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 12 }}>Quick Actions</div>
            {[
              { icon: '⊕', label: 'New Bill',     color: 'var(--accent)',  path: '/billing' },
              { icon: '📦', label: 'Stock Check',  color: 'var(--blue)',   path: '/stock' },
              { icon: '🚚', label: 'New Purchase', color: 'var(--amber)',  path: '/purchasing' },
              { icon: '💳', label: 'Credit',       color: 'var(--purple)', path: '/credit' },
            ].map(a => (
              <button key={a.path} onClick={() => nav(a.path)} style={{
                width: '100%', display: 'flex', alignItems: 'center', gap: 12,
                padding: '10px 12px', borderRadius: 10, border: 'none',
                background: 'var(--bg3)', cursor: 'pointer', fontSize: 14, fontWeight: 700,
                fontFamily: 'var(--font)', marginBottom: 6, color: 'var(--ink)',
                transition: 'background 0.15s',
              }}
                onMouseEnter={e => e.currentTarget.style.background = 'var(--bg4)'}
                onMouseLeave={e => e.currentTarget.style.background = 'var(--bg3)'}
              >
                <span style={{ fontSize: 18, color: a.color }}>{a.icon}</span>
                {a.label}
              </button>
            ))}
          </Card>

          {/* Low stock */}
          {lowStockItems.length > 0 && (
            <Card style={{ padding: '16px 18px', flex: 1 }}>
              <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--red)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 10 }}>⚠ Low Stock</div>
              {lowStockItems.map(p => (
                <div key={p.id} style={{ display: 'flex', justifyContent: 'space-between', marginBottom: 8, fontSize: 13 }}>
                  <span style={{ color: 'var(--text2)', fontWeight: 600 }} className="truncate">{p.name}</span>
                  <span style={{ fontFamily: 'var(--mono)', fontWeight: 800, color: p.stock_status === 'out' ? 'var(--red)' : 'var(--amber)', flexShrink: 0, marginLeft: 8 }}>
                    {p.stock_status === 'out' ? 'OUT' : p.quantity_on_hand}
                  </span>
                </div>
              ))}
            </Card>
          )}
        </div>
      </div>

      {/* Recent bills */}
      <Card>
        <div style={{ padding: '18px 24px', borderBottom: '2px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
          <div style={{ fontWeight: 800, fontSize: 16 }}>Recent Bills</div>
          <button onClick={() => nav('/bills')} style={{ background: 'none', border: 'none', color: 'var(--accent)', cursor: 'pointer', fontSize: 14, fontWeight: 700 }}>View all →</button>
        </div>
        <div style={{ overflowX: 'auto' }}>
          <table style={{ width: '100%', borderCollapse: 'collapse', fontSize: 14 }}>
            <thead>
              <tr>{['Invoice','Date','Total','Status'].map(h => (
                <th key={h} style={{ padding: '10px 18px', textAlign: h === 'Total' ? 'right' : 'left', color: 'var(--text3)', fontSize: 11, fontWeight: 700, letterSpacing: 1, textTransform: 'uppercase', borderBottom: '2px solid var(--border)' }}>{h}</th>
              ))}</tr>
            </thead>
            <tbody>
              {recentBills.map(b => (
                <tr key={b.id} style={{ borderBottom: '1px solid var(--border)' }}>
                  <td style={{ padding: '12px 18px', fontFamily: 'var(--mono)', fontSize: 13, fontWeight: 600, color: 'var(--accent)' }}>{b.bill_number}</td>
                  <td style={{ padding: '12px 18px', color: 'var(--text2)', fontWeight: 600 }}>{b.bill_date}</td>
                  <td style={{ padding: '12px 18px', textAlign: 'right', fontFamily: 'var(--mono)', fontWeight: 800 }}>{fmt(b.total_amount)}</td>
                  <td style={{ padding: '12px 18px' }}>
                    <span style={{ background: b.status === 'paid' ? 'var(--green-bg)' : b.status === 'cancelled' ? 'var(--red-bg)' : 'var(--amber-bg)', color: b.status === 'paid' ? 'var(--green)' : b.status === 'cancelled' ? 'var(--red)' : 'var(--amber)', borderRadius: 20, padding: '3px 10px', fontSize: 12, fontWeight: 700 }}>
                      {b.status}
                    </span>
                  </td>
                </tr>
              ))}
              {recentBills.length === 0 && <tr><td colSpan={4} style={{ padding: '30px', textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>No bills yet</td></tr>}
            </tbody>
          </table>
        </div>
      </Card>
    </div>
  )
}
