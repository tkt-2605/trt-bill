import { useState, useEffect } from 'react'
import { useLocation, useNavigate } from 'react-router-dom'
import { useBilling } from '../context/BillingContext'
import { useAuth } from '../store/authStore'
import { supabase } from '../lib/supabase'

// Full nav definition with required roles
const NAV = [
  { path: '/',           icon: '◈',  label: 'Dashboard',               roles: ['admin'] },
  { path: '/billing',    icon: '🧾', label: 'Billing',    accent: true, roles: ['admin', 'cashier'] },
  { path: '/bills',      icon: '📋', label: 'Bills',                   roles: ['admin', 'cashier'] },
  { path: '/returns',    icon: '🔄', label: 'Returns History',         roles: ['admin', 'cashier'] },
  { path: '/quotations', icon: '📝', label: 'Quotations',              roles: ['admin', 'cashier'] },
  { path: '/inventory',  icon: '📦', label: 'Inventory',               roles: ['admin', 'cashier', 'stock_manager'] },
  { path: '/purchasing', icon: '🚚', label: 'Purchasing',              roles: ['admin', 'stock_manager'] },
  { path: '/suppliers',  icon: '🏭', label: 'Suppliers',               roles: ['admin', 'stock_manager'] },
  { path: '/customers',  icon: '👤', label: 'Customers',               roles: ['admin', 'cashier'] },
  { path: '/credit',     icon: '💳', label: 'Credit',                  roles: ['admin', 'cashier'] },
  { path: '/cash-counter', icon: '💰', label: 'Cash Counter',          roles: ['admin', 'cashier'] },
  { path: '/reports',    icon: '📊', label: 'Reports',                 roles: ['admin'] },
  { path: '/activity',   icon: '📜', label: 'Activity Log',            roles: ['admin'] },
  { path: '/users',      icon: '👥', label: 'Users',                   roles: ['admin'] },
]

const ROLE_COLORS = {
  admin:         { color: '#7c3aed', bg: '#ede9fe', label: 'Admin' },
  cashier:       { color: '#0284c7', bg: '#e0f2fe', label: 'Cashier' },
  stock_manager: { color: '#059669', bg: '#d1fae5', label: 'Stock Mgr' },
}

function TRTLogo() {
  return (
    <svg width="36" height="36" viewBox="0 0 36 36" fill="none" xmlns="http://www.w3.org/2000/svg">
      <rect width="36" height="36" rx="10" fill="var(--accent)"/>
      <rect x="9" y="9" width="18" height="18" rx="2" fill="white" fill-opacity="0.2"/>
      <path d="M13 13H23" stroke="white" stroke-width="2" stroke-linecap="round"/>
      <path d="M13 18H23" stroke="white" stroke-opacity="0.6" stroke-width="2" stroke-linecap="round"/>
      <path d="M13 23H18" stroke="white" stroke-opacity="0.4" stroke-width="2" stroke-linecap="round"/>
    </svg>
  )
}

export default function Sidebar() {
  const loc    = useLocation()
  const nav    = useNavigate()
  const { tabs } = useBilling()
  const { user, logout } = useAuth()
  const activeBillCount = tabs.filter(t => !t.done && (t.items?.length || 0) > 0).length
  const [dbStatus, setDbStatus] = useState('checking')

  useEffect(() => {
    supabase.from('products').select('id', { count: 'exact', head: true })
      .then(({ error }) => setDbStatus(error ? 'error' : 'connected'))
      .catch(() => setDbStatus('error'))
  }, [])

  const statusInfo = {
    checking:  { color: 'var(--text3)', label: 'Checking…' },
    connected: { color: 'var(--green)', label: 'DB Connected' },
    error:     { color: 'var(--red)',   label: 'DB Unreachable' },
  }[dbStatus]

  // Filter nav items to only those the current user's role can see
  const visibleNav = NAV.filter(item => !user || item.roles.includes(user.role))

  const roleInfo = user ? (ROLE_COLORS[user.role] || { color: 'var(--text2)', bg: 'var(--bg3)', label: user.role }) : null

  function handleLogout() {
    logout()
    nav('/login')
  }

  return (
    <aside style={{
      width: 210, background: 'var(--bg2)', borderRight: '1.5px solid var(--border)',
      display: 'flex', flexDirection: 'column', flexShrink: 0,
      height: '100vh', position: 'sticky', top: 0,
    }}>
      {/* Logo */}
      <div style={{ padding: '16px 16px 12px', borderBottom: '1.5px solid var(--border)' }}>
        <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
          <TRTLogo />
          <div>
            <div style={{ fontWeight: 900, fontSize: 20, letterSpacing: -0.5, color: 'var(--ink)' }}>TRT</div>
          </div>
        </div>
      </div>

      {/* Nav */}
      <nav style={{ flex: 1, padding: '8px 8px', overflowY: 'auto' }}>
        {visibleNav.map(item => {
          const active = item.path === '/'
            ? loc.pathname === '/'
            : loc.pathname.startsWith(item.path)
          const isBilling = item.path === '/billing'
          return (
            <button key={item.path} onClick={() => nav(item.path)} style={{
              width: '100%', display: 'flex', alignItems: 'center', gap: 9,
              padding: '9px 11px', borderRadius: 9, border: 'none',
              background: active ? (item.accent ? 'var(--accent)' : 'var(--bg3)') : 'transparent',
              color: active ? (item.accent ? '#fff' : 'var(--ink)') : 'var(--text2)',
              cursor: 'pointer', fontSize: 13, fontFamily: 'var(--font)',
              fontWeight: active ? 800 : 600, marginBottom: 1,
              textAlign: 'left', transition: 'all 0.12s',
              borderLeft: active && !item.accent ? '3px solid var(--accent)' : '3px solid transparent',
            }}
              onMouseEnter={e => { if (!active) e.currentTarget.style.background = 'var(--bg3)' }}
              onMouseLeave={e => { if (!active) e.currentTarget.style.background = 'transparent' }}
            >
              <span style={{ fontSize: 15, width: 20, textAlign: 'center', flexShrink: 0 }}>{item.icon}</span>
              <span style={{ flex: 1 }}>{item.label}</span>
              {isBilling && activeBillCount > 0 && (
                <span style={{
                  background: active ? 'rgba(255,255,255,0.3)' : 'var(--accent)',
                  color: '#fff', borderRadius: 20, fontSize: 10, fontWeight: 800,
                  padding: '1px 6px', lineHeight: '16px',
                }}>{activeBillCount}</span>
              )}
            </button>
          )
        })}
      </nav>

      {/* User info panel */}
      {user && (
        <div style={{ padding: '10px 12px', borderTop: '1.5px solid var(--border)' }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: 9, marginBottom: 8 }}>
            {/* Avatar */}
            <div style={{
              width: 32, height: 32, borderRadius: 10, flexShrink: 0,
              background: roleInfo.color, display: 'flex', alignItems: 'center', justifyContent: 'center',
              fontWeight: 900, fontSize: 13, color: '#fff',
            }}>
              {(user.full_name || user.username).charAt(0).toUpperCase()}
            </div>
            <div style={{ flex: 1, minWidth: 0 }}>
              <div style={{ fontWeight: 800, fontSize: 12, color: 'var(--ink)', whiteSpace: 'nowrap', overflow: 'hidden', textOverflow: 'ellipsis' }}>
                {user.full_name || user.username}
              </div>
              <span style={{
                background: roleInfo.bg, color: roleInfo.color,
                borderRadius: 20, padding: '1px 7px', fontSize: 10, fontWeight: 700,
              }}>
                {roleInfo.label}
              </span>
            </div>
            {/* Logout button */}
            <button
              id="logout-btn"
              onClick={handleLogout}
              title="Logout"
              style={{
                background: 'none', border: 'none', cursor: 'pointer', padding: 6,
                borderRadius: 7, color: 'var(--text3)', fontSize: 16, lineHeight: 1,
                transition: 'background 0.12s, color 0.12s', flexShrink: 0,
              }}
              onMouseEnter={e => { e.currentTarget.style.background = 'var(--red-bg)'; e.currentTarget.style.color = 'var(--red)' }}
              onMouseLeave={e => { e.currentTarget.style.background = 'none'; e.currentTarget.style.color = 'var(--text3)' }}
            >
              ⎋
            </button>
          </div>

          {/* DB status / Brand footer */}
          <div onClick={() => dbStatus === 'error' && window.location.reload()}
            style={{ 
              display: 'flex', alignItems: 'center', justifyContent: 'center', gap: 6,
              marginTop: 12, paddingTop: 8, borderTop: '1px solid var(--border)', 
              cursor: dbStatus === 'error' ? 'pointer' : 'default',
              title: statusInfo.label
            }}>
            <span style={{ 
              width: 6, height: 6, borderRadius: '50%', background: statusInfo.color, 
              display: 'inline-block', animation: dbStatus === 'checking' ? 'pulse 1s infinite' : 'none' 
            }} />
            <span style={{ fontSize: 10, fontWeight: 700, color: 'var(--text3)', letterSpacing: 0.5 }}>
              TRT CRM solutions
            </span>
          </div>
        </div>
      )}
    </aside>
  )
}
