// src/pages/Login.jsx
// Staff login via verify_user_credentials RPC.
// The RPC does bcrypt comparison server-side — passwords never travel in plaintext.
import { useState, useEffect } from 'react'
import { useNavigate, useLocation } from 'react-router-dom'
import { supabase } from '../lib/supabase'
import { useAuthStore, defaultPageForRole } from '../store/authStore'
import toast from 'react-hot-toast'

function TRTLogo() {
  return (
    <svg width="52" height="52" viewBox="0 0 52 52" fill="none" xmlns="http://www.w3.org/2000/svg">
      <rect width="52" height="52" rx="14" fill="#e85d04"/>
      <rect x="13" y="13" width="26" height="26" rx="3" fill="white" fillOpacity="0.2"/>
      <path d="M19 19H33" stroke="white" strokeWidth="3" strokeLinecap="round"/>
      <path d="M19 26H33" stroke="white" strokeOpacity="0.6" strokeWidth="3" strokeLinecap="round"/>
      <path d="M19 33H26" stroke="white" strokeOpacity="0.4" strokeWidth="3" strokeLinecap="round"/>
    </svg>
  )
}

const ROLE_LABELS = {
  admin:         { label: 'Admin',         color: '#7c3aed' },
  cashier:       { label: 'Cashier',       color: '#0284c7' },
  stock_manager: { label: 'Stock Manager', color: '#059669' },
}

export default function Login() {
  const navigate  = useNavigate()
  const location  = useLocation()
  const login     = useAuthStore((s) => s.login)

  const [username, setUsername] = useState('')
  const [password, setPassword] = useState('')
  const [registerName, setRegisterName] = useState('')
  const [loading,  setLoading]  = useState(false)
  const [registers, setRegisters] = useState([])

  useEffect(() => {
    async function fetchRegisters() {
      const { data, error } = await supabase.rpc('get_active_registers')
      if (!error && data && data.length > 0) {
        setRegisters(data.map(r => r.register_name))
        setRegisterName(data[0].register_name)
      } else {
        setRegisters(['Main Register'])
        setRegisterName('Main Register')
      }
    }
    fetchRegisters()
  }, [])

  const from = location.state?.from || null

  async function handleLogin(e) {
    e.preventDefault()
    if (!username.trim() || !password.trim()) {
      toast.error('Enter username and password')
      return
    }
    if (!registerName.trim()) {
      toast.error('Select a cash counter')
      return
    }
    setLoading(true)
    try {
      const { data, error } = await supabase.rpc('verify_user_credentials', {
        p_username: username.trim().toLowerCase(),
        p_password: password,
      })

      if (error) throw error

      if (!data || data.length === 0) {
        toast.error('Invalid username or password')
        return
      }

      const userRow = data[0]
      login(userRow, registerName.trim())
      toast.success(`Welcome, ${userRow.full_name || userRow.username}!`)

      const dest = from && from !== '/login' ? from : defaultPageForRole(userRow.role)
      navigate(dest, { replace: true })
    } catch (err) {
      toast.error(err.message || 'Login failed')
    } finally {
      setLoading(false)
    }
  }

  const inp = {
    width: '100%', padding: '14px 16px', borderRadius: 12,
    background: 'rgba(255,255,255,0.07)', border: '1.5px solid rgba(255,255,255,0.12)',
    color: '#fff', fontSize: 15, fontFamily: 'inherit', fontWeight: 600,
    outline: 'none', transition: 'border-color 0.15s', boxSizing: 'border-box',
  }

  return (
    <div style={{
      minHeight: '100vh', display: 'flex', alignItems: 'center', justifyContent: 'center',
      background: 'linear-gradient(135deg, #0f172a 0%, #1e3a5f 50%, #0f172a 100%)',
      fontFamily: 'var(--font, system-ui, sans-serif)', padding: 24,
    }}>
      <div style={{ position: 'fixed', top: '10%', left: '5%', width: 400, height: 400, borderRadius: '50%', background: 'rgba(232,93,4,0.1)', filter: 'blur(80px)', pointerEvents: 'none' }} />
      <div style={{ position: 'fixed', bottom: '10%', right: '5%', width: 300, height: 300, borderRadius: '50%', background: 'rgba(124,58,237,0.1)', filter: 'blur(60px)', pointerEvents: 'none' }} />

      <div style={{ width: '100%', maxWidth: 420, position: 'relative', zIndex: 1 }}>
        <div style={{
          background: 'rgba(255,255,255,0.03)', border: '1px solid rgba(255,255,255,0.1)',
          borderRadius: 24, padding: '40px 36px', backdropFilter: 'blur(20px)',
          boxShadow: '0 32px 64px rgba(0,0,0,0.4)',
        }}>
          <div style={{ textAlign: 'center', marginBottom: 36 }}>
            <div style={{ display: 'flex', justifyContent: 'center', marginBottom: 16 }}>
              <TRTLogo />
            </div>
            <div style={{ fontSize: 32, fontWeight: 900, color: '#fff', letterSpacing: -1, marginBottom: 4 }}>TRT</div>
            <div style={{ fontSize: 13, color: 'rgba(255,255,255,0.45)', fontWeight: 600 }}>Sign in to your account</div>
          </div>

          <form onSubmit={handleLogin}>
            <div style={{ marginBottom: 16 }}>
              <label style={{ display: 'block', fontSize: 11, fontWeight: 700, color: 'rgba(255,255,255,0.5)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>
                Username
              </label>
              <input
                type="text" value={username} onChange={e => setUsername(e.target.value)}
                autoFocus autoCapitalize="off" autoComplete="username"
                placeholder="Enter your username"
                style={inp}
                onFocus={e => e.target.style.borderColor = 'rgba(232,93,4,0.6)'}
                onBlur={e => e.target.style.borderColor = 'rgba(255,255,255,0.12)'}
              />
            </div>

            <div style={{ marginBottom: 28 }}>
              <label style={{ display: 'block', fontSize: 11, fontWeight: 700, color: 'rgba(255,255,255,0.5)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>
                Password
              </label>
              <input
                type="password" value={password} onChange={e => setPassword(e.target.value)}
                autoComplete="current-password"
                placeholder="Enter your password"
                style={inp}
                onFocus={e => e.target.style.borderColor = 'rgba(232,93,4,0.6)'}
                onBlur={e => e.target.style.borderColor = 'rgba(255,255,255,0.12)'}
              />
            </div>

            <div style={{ marginBottom: 32 }}>
              <label style={{ display: 'block', fontSize: 11, fontWeight: 700, color: 'rgba(255,255,255,0.5)', textTransform: 'uppercase', letterSpacing: 1, marginBottom: 8 }}>
                Cash Counter
              </label>
              <select
                value={registerName} onChange={e => setRegisterName(e.target.value)}
                style={{
                  ...inp,
                  appearance: 'none',
                  cursor: 'pointer',
                  backgroundImage: 'url("data:image/svg+xml;utf8,<svg fill=%23fff height=20 width=20 viewBox=0 0 24 24 xmlns=http://www.w3.org/2000/svg><path d=\'M7 10l5 5 5-5z\'/></svg>")',
                  backgroundRepeat: 'no-repeat',
                  backgroundPosition: 'right 16px center',
                }}
              >
                {registers.map(r => (
                  <option key={r} style={{color: '#000'}} value={r}>{r}</option>
                ))}
              </select>
            </div>

            <button
              type="submit" disabled={loading}
              style={{
                width: '100%', padding: '16px', borderRadius: 14,
                background: loading ? 'rgba(232,93,4,0.4)' : 'linear-gradient(135deg, #e85d04, #c44d00)',
                color: '#fff', fontFamily: 'inherit', fontSize: 16, fontWeight: 800,
                border: 'none', cursor: loading ? 'not-allowed' : 'pointer',
                transition: 'all 0.2s', letterSpacing: 0.3,
                boxShadow: loading ? 'none' : '0 8px 24px rgba(232,93,4,0.35)',
              }}
            >
              {loading ? '⏳ Signing in…' : '→ Sign In'}
            </button>
          </form>

          <div style={{ marginTop: 32, paddingTop: 24, borderTop: '1px solid rgba(255,255,255,0.08)' }}>
            <div style={{ fontSize: 11, color: 'rgba(255,255,255,0.3)', fontWeight: 700, textTransform: 'uppercase', letterSpacing: 1, marginBottom: 12, textAlign: 'center' }}>
              Access Levels
            </div>
            <div style={{ display: 'flex', gap: 8, justifyContent: 'center', flexWrap: 'wrap' }}>
              {Object.entries(ROLE_LABELS).map(([key, { label, color }]) => (
                <span key={key} style={{
                  background: `${color}22`, color, border: `1px solid ${color}44`,
                  borderRadius: 20, padding: '3px 10px', fontSize: 11, fontWeight: 700,
                }}>
                  {label}
                </span>
              ))}
            </div>
          </div>
        </div>

        <div style={{ textAlign: 'center', marginTop: 20, fontSize: 11, color: 'rgba(255,255,255,0.3)', fontWeight: 700, letterSpacing: 0.5 }}>
          TRT CRM solutions · v3.0
        </div>
      </div>
    </div>
  )
}
