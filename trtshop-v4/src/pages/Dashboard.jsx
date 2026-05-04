import { useState, useEffect } from 'react'
import { useNavigate } from 'react-router-dom'
import { AreaChart, Area, XAxis, YAxis, Tooltip, ResponsiveContainer } from 'recharts'
import { supabase } from '../lib/supabase'
import { Card, StatCard, fmt, PageHeader, Spinner, Table, Badge, Btn } from '../components/UI'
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
    const todayBills = bills.filter(b => b.bill_date === today && b.status !== 'cancelled')
    const todayPaidBills = todayBills.filter(b => b.status === 'paid')
    
    // Unify Revenue Definition: All Non-Cancelled Bills Minus Daily Refunds
    const chartResData = chartRes.data || []
    const todaySalesRow = chartResData.find(r => r.bill_date === today)
    const todayRevenue = todaySalesRow ? parseFloat(todaySalesRow.total_revenue || 0) : 0
    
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
    <div className="fade-up" style={{ padding: '0 0 40px 0' }}>
      {/* ── STICKY HEADER ── */}
      <div style={{ 
        padding: '16px 24px', 
        borderBottom: '1px solid var(--border)', 
        background: 'var(--bg2)', 
        display: 'flex', 
        justifyContent: 'space-between', 
        alignItems: 'center', 
        position: 'sticky', 
        top: 0, 
        zIndex: 100 
      }}>
        <div>
          <h1 style={{ fontSize: '1.25rem', fontWeight: 600, margin: 0, color: 'var(--text)' }}>Dashboard</h1>
          <div style={{ fontSize: '0.8125rem', color: 'var(--text3)', marginTop: 2 }}>{new Date().toLocaleDateString('en-IN', { weekday: 'long', year: 'numeric', month: 'long', day: 'numeric' })}</div>
        </div>

        <Btn onClick={() => nav('/billing')} variant="accent" size="md">⊕ New Bill</Btn>
      </div>

      <div style={{ padding: '24px' }}>
        {/* ── STATS GRID ── */}
        <div style={{ display: 'grid', gridTemplateColumns: 'repeat(4,1fr)', gap: 16, marginBottom: 24 }}>
          <StatCard label="Today's Revenue" value={fmt(stats.todayRevenue)} icon="₹" color="var(--accent)" sub={`${stats.todayPaid} bills processed`} />
          <StatCard label="Transactions" value={stats.todayBills} icon="🧾" color="var(--blue)" sub={stats.todayUnpaid > 0 ? `${stats.todayUnpaid} pending payments` : 'All caught up'} />
          <StatCard label="Credit Balance" value={fmt(stats.credit)} icon="💳" color="var(--amber)" sub="Outstanding dues" />
          <StatCard label="Inventory Alerts" value={stats.lowStock} icon="📦" color="var(--red)" sub={stats.lowStock > 0 ? 'Restock recommended' : 'Stock healthy'} />
        </div>

        <div style={{ display: 'grid', gridTemplateColumns: '1fr 320px', gap: 24, marginBottom: 24 }}>
          {/* ── MAIN CHART area ── */}
          <Card style={{ padding: '24px' }}>
            <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 24 }}>
              <div>
                <div style={{ fontWeight: 600, fontSize: '1rem', color: 'var(--text)' }}>Revenue Analysis</div>
                <div style={{ fontSize: '0.8125rem', color: 'var(--text3)', marginTop: 2 }}>Daily sales performance — last 14 days</div>
              </div>
              <div style={{ fontSize: '0.75rem', fontWeight: 600, color: 'var(--accent)', background: 'var(--bg3)', padding: '4px 10px', borderRadius: 6 }}>+12% Trend</div>
            </div>

            {chartData.length === 0
              ? <div style={{ height: 260, display: 'flex', alignItems: 'center', justifyContent: 'center', color: 'var(--text3)', fontWeight: 500 }}>No sales data available</div>
              : <ResponsiveContainer width="100%" height={260}>
                  <AreaChart data={chartData} margin={{ top: 10, right: 10, left: -20, bottom: 0 }}>
                    <defs>
                      <linearGradient id="chartGradient" x1="0" y1="0" x2="0" y2="1">
                        <stop offset="5%" stopColor="var(--accent)" stopOpacity={0.15} />
                        <stop offset="95%" stopColor="var(--accent)" stopOpacity={0.01} />
                      </linearGradient>
                    </defs>
                    <XAxis 
                      dataKey="label" 
                      tick={{ fill: 'var(--text3)', fontSize: 10, fontWeight: 500 }} 
                      axisLine={false} 
                      tickLine={false} 
                      dy={10}
                    />
                    <YAxis 
                      tick={{ fill: 'var(--text3)', fontSize: 10, fontWeight: 500 }} 
                      axisLine={false} 
                      tickLine={false} 
                      tickFormatter={v => '₹' + v} 
                    />
                    <Tooltip 
                      contentStyle={{ background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 12, boxShadow: 'var(--shadow-lg)', fontSize: '0.8125rem', fontWeight: 600 }} 
                      itemStyle={{ color: 'var(--accent)' }}
                      formatter={v => [fmt(v), 'Revenue']} 
                    />
                    <Area 
                      type="monotone" 
                      dataKey="revenue" 
                      stroke="var(--accent)" 
                      strokeWidth={3} 
                      fill="url(#chartGradient)" 
                      animationDuration={1500}
                    />
                  </AreaChart>
                </ResponsiveContainer>
            }
          </Card>

          {/* ── SIDEBAR area ── */}
          <div style={{ display: 'flex', flexDirection: 'column', gap: 24 }}>
            {/* Quick links */}
            <Card style={{ padding: '20px' }}>
              <div style={{ fontSize: '0.6875rem', fontWeight: 700, color: 'var(--text3)', textTransform: 'uppercase', letterSpacing: '0.05em', marginBottom: 16 }}>Control center</div>
              <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 10 }}>
                {[
                  { icon: '🧾', label: 'Billing', color: 'var(--accent)', path: '/billing' },
                  { icon: '📦', label: 'Inventory', color: 'var(--blue)', path: '/stock' },
                  { icon: '🚛', label: 'Purchases', color: 'var(--amber)', path: '/purchasing' },
                  { icon: '📊', label: 'Activity', color: 'var(--purple)', path: '/credit' },
                ].map(a => (
                  <button key={a.path} onClick={() => nav(a.path)} style={{
                    display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 8,
                    padding: '16px 8px', borderRadius: 12, border: '1px solid var(--border)',
                    background: 'var(--bg)', cursor: 'pointer', transition: 'all 0.2s cubic-bezier(0.4, 0, 0.2, 1)',
                    fontFamily: 'var(--font)', color: 'var(--text2)'
                  }}
                    onMouseEnter={e => { e.currentTarget.style.borderColor = a.color; e.currentTarget.style.background = a.color + '05'; e.currentTarget.style.transform = 'translateY(-2px)' }}
                    onMouseLeave={e => { e.currentTarget.style.borderColor = 'var(--border)'; e.currentTarget.style.background = 'var(--bg)'; e.currentTarget.style.transform = 'translateY(0)' }}
                  >
                    <span style={{ fontSize: '1.25rem' }}>{a.icon}</span>
                    <span style={{ fontSize: '0.75rem', fontWeight: 600 }}>{a.label}</span>
                  </button>
                ))}
              </div>
            </Card>

            {/* Critical Stock alerts */}
            {lowStockItems.length > 0 && (
              <Card style={{ padding: '20px', flex: 1 }}>
                <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', marginBottom: 16 }}>
                  <div style={{ fontSize: '0.6875rem', fontWeight: 700, color: 'var(--red)', textTransform: 'uppercase', letterSpacing: '0.05em' }}>Inventory Alerts</div>
                  <Badge color="red" bg="var(--red-bg)">{lowStockItems.length}</Badge>
                </div>
                <div style={{ display: 'flex', flexDirection: 'column', gap: 12 }}>
                  {lowStockItems.map(p => (
                    <div key={p.id} style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
                      <div style={{ width: 6, height: 6, borderRadius: 10, background: p.stock_status === 'out' ? 'var(--red)' : 'var(--amber)' }} />
                      <div style={{ flex: 1, minWidth: 0 }}>
                        <div style={{ fontSize: '0.8125rem', fontWeight: 500, color: 'var(--text)' }} className="truncate">{p.name}</div>
                        <div style={{ fontSize: '0.6875rem', color: 'var(--text3)' }}>{p.brand}</div>
                      </div>
                      <div style={{ fontFamily: 'var(--mono)', fontSize: '0.75rem', fontWeight: 600, color: p.stock_status === 'out' ? 'var(--red)' : 'var(--amber)' }}>
                        {p.stock_status === 'out' ? 'OUT' : p.quantity_on_hand}
                      </div>
                    </div>
                  ))}
                </div>
              </Card>
            )}
          </div>
        </div>

        {/* ── RECENT ACTIVITY table ── */}
        <Card>
          <div style={{ padding: '20px 24px', borderBottom: '1px solid var(--border)', display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
            <div>
              <div style={{ fontWeight: 600, fontSize: '1rem' }}>Recent Transactions</div>
              <div style={{ fontSize: '0.8125rem', color: 'var(--text3)', marginTop: 2 }}>Visual history of latest customer invoices</div>
            </div>
            <button onClick={() => nav('/bills')} style={{ background: 'none', border: 'none', color: 'var(--accent)', cursor: 'pointer', fontSize: '0.8125rem', fontWeight: 600 }}>Browse all bills →</button>
          </div>
          
          <Table
            rows={recentBills}
            columns={[
              { 
                key: 'bill_number', 
                label: 'Invoice', 
                render: r => <span style={{ fontFamily: 'var(--mono)', fontWeight: 600, color: 'var(--accent)' }}>#{r.bill_number}</span> 
              },
              { 
                key: 'bill_date', 
                label: 'Issued Date', 
                render: r => <span style={{ fontWeight: 500, color: 'var(--text2)' }}>{new Date(r.bill_date).toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' })}</span> 
              },
              { 
                key: 'total_amount', 
                label: 'Total Value', 
                right: true, 
                render: r => <span style={{ fontFamily: 'var(--mono)', fontWeight: 600 }}>{fmt(r.total_amount)}</span> 
              },
              { 
                key: 'status', 
                label: 'Payment Status', 
                right: true,
                render: r => (
                  <Badge color={r.status === 'paid' ? 'var(--green)' : r.status === 'cancelled' ? 'var(--red)' : 'var(--amber)'}>
                    {r.status.toUpperCase()}
                  </Badge>
                )
              }
            ]}
            emptyMsg="No recent activity found"
          />
        </Card>
      </div>
    </div>
  )
}
