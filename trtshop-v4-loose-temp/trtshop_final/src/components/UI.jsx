import { useState } from 'react'
import { createPortal } from 'react-dom'

export const fmt = (n) => '₹' + (parseFloat(n)||0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })

export function Spinner({ size = 20, color = 'var(--accent)' }) {
  return <div style={{ width: size, height: size, border: `2.5px solid ${color}22`, borderTop: `2.5px solid ${color}`, borderRadius: '50%', animation: 'spin 0.7s linear infinite', display: 'inline-block', flexShrink: 0 }} />
}

export function Card({ children, style, onClick, className }) {
  return (
    <div className={className} onClick={onClick} style={{
      background: 'var(--bg2)', border: '1.5px solid var(--border)',
      borderRadius: 'var(--r-lg)', ...style,
      cursor: onClick ? 'pointer' : undefined,
      transition: onClick ? 'all 0.15s' : undefined,
    }}
      onMouseEnter={onClick ? e => { e.currentTarget.style.borderColor = 'var(--accent)'; e.currentTarget.style.transform = 'translateY(-1px)' } : undefined}
      onMouseLeave={onClick ? e => { e.currentTarget.style.borderColor = 'var(--border)'; e.currentTarget.style.transform = 'none' } : undefined}
    >{children}</div>
  )
}

export function Btn({ children, variant = 'primary', onClick, disabled, style, size = 'md', type = 'button', loading }) {
  const sizes = {
    sm:  { padding: '7px 16px',  fontSize: 13, borderRadius: 8 },
    md:  { padding: '10px 22px', fontSize: 15, borderRadius: 10 },
    lg:  { padding: '14px 32px', fontSize: 17, borderRadius: 12 },
    xl:  { padding: '18px 40px', fontSize: 20, borderRadius: 14 },
  }
  const variants = {
    primary: { background: 'var(--accent)',  color: '#fff',          border: 'none', fontWeight: 800 },
    success: { background: 'var(--green)',   color: '#fff',          border: 'none', fontWeight: 800 },
    danger:  { background: 'var(--red)',     color: '#fff',          border: 'none', fontWeight: 700 },
    ghost:   { background: 'transparent',   color: 'var(--text2)',  border: '1.5px solid var(--border)', fontWeight: 600 },
    outline: { background: 'transparent',   color: 'var(--accent)', border: '1.5px solid var(--accent)', fontWeight: 700 },
    amber:   { background: 'var(--amber-bg)',color: 'var(--amber)',  border: '1.5px solid var(--amber)', fontWeight: 700 },
    soft:    { background: 'var(--bg3)',     color: 'var(--text)',   border: '1.5px solid var(--border)', fontWeight: 600 },
  }
  return (
    <button type={type} onClick={onClick} disabled={disabled || loading} style={{
      ...sizes[size], ...variants[variant],
      cursor: (disabled || loading) ? 'not-allowed' : 'pointer',
      opacity: disabled ? 0.5 : 1,
      display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: 8,
      transition: 'all 0.15s', letterSpacing: 0.2,
      ...style,
    }}
      onMouseEnter={e => { if (!disabled && !loading) e.currentTarget.style.filter = 'brightness(1.08)' }}
      onMouseLeave={e => { e.currentTarget.style.filter = 'none' }}
      onMouseDown={e => { if (!disabled && !loading) e.currentTarget.style.transform = 'scale(0.97)' }}
      onMouseUp={e => { e.currentTarget.style.transform = 'none' }}
    >
      {loading ? <Spinner size={size === 'lg' || size === 'xl' ? 20 : 16} color="currentColor" /> : children}
    </button>
  )
}

export function Input({ label, value, onChange, type = 'text', placeholder, style, step, min, max, autoFocus, onKeyDown, suffix, large }) {
  const [focus, setFocus] = useState(false)
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 5, ...style }}>
      {label && <label style={{ fontSize: 12, fontWeight: 700, color: 'var(--text2)', letterSpacing: 0.5, textTransform: 'uppercase' }}>{label}</label>}
      <div style={{ position: 'relative' }}>
        <input
          type={type} value={value} onChange={onChange}
          placeholder={placeholder} step={step} min={min} max={max}
          autoFocus={autoFocus} onKeyDown={onKeyDown}
          onFocus={() => setFocus(true)} onBlur={() => setFocus(false)}
          style={{
            background: 'var(--bg)',
            border: `2px solid ${focus ? 'var(--accent)' : 'var(--border)'}`,
            borderRadius: 10, padding: large ? '14px 16px' : '10px 14px',
            color: 'var(--text)', fontSize: large ? 18 : 14,
            fontFamily: type === 'number' ? 'var(--mono)' : 'var(--font)',
            fontWeight: 600, width: '100%', outline: 'none',
            paddingRight: suffix ? 48 : undefined,
            transition: 'border-color 0.15s',
          }}
        />
        {suffix && <span style={{ position: 'absolute', right: 14, top: '50%', transform: 'translateY(-50%)', color: 'var(--text3)', fontSize: 13, fontWeight: 600 }}>{suffix}</span>}
      </div>
    </div>
  )
}

export function Select({ label, value, onChange, options, style, large }) {
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 5, ...style }}>
      {label && <label style={{ fontSize: 12, fontWeight: 700, color: 'var(--text2)', letterSpacing: 0.5, textTransform: 'uppercase' }}>{label}</label>}
      <select value={value} onChange={onChange} style={{
        background: 'var(--bg)', border: '2px solid var(--border)',
        borderRadius: 10, padding: large ? '14px 16px' : '10px 14px',
        color: 'var(--text)', fontSize: large ? 16 : 14, fontFamily: 'var(--font)',
        fontWeight: 600, width: '100%', outline: 'none', cursor: 'pointer',
      }}
        onFocus={e => e.target.style.borderColor = 'var(--accent)'}
        onBlur={e => e.target.style.borderColor = 'var(--border)'}
      >
        {options.map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
      </select>
    </div>
  )
}

export function Badge({ children, color = 'var(--accent)', bg }) {
  return (
    <span style={{
      background: bg || color + '18', color, border: `1.5px solid ${color}44`,
      borderRadius: 20, padding: '2px 10px', fontSize: 12, fontWeight: 700,
      letterSpacing: 0.3, whiteSpace: 'nowrap', display: 'inline-block',
    }}>{children}</span>
  )
}

export function Modal({ open, onClose, title, children, width = 500 }) {
  if (!open) return null
  return createPortal(
    <div className="fade-in" onClick={e => e.target === e.currentTarget && onClose()} style={{
      position: 'fixed', inset: 0, zIndex: 1000,
      background: 'rgba(0,0,0,0.6)', backdropFilter: 'blur(8px)',
      overflowY: 'auto',
      WebkitOverflowScrolling: 'touch',
      display: 'flex', alignItems: 'center', justifyContent: 'center',
    }}>
      <div style={{ padding: '32px 16px', minHeight: '100%', display: 'flex', alignItems: 'flex-start', justifyContent: 'center' }}
        onClick={e => e.target === e.currentTarget && onClose()}>
        <div className="pop" style={{
          background: 'var(--bg2)', border: '2px solid var(--border)',
          borderRadius: 'var(--r-xl)', width: width, maxWidth: '100%',
          boxShadow: '0 24px 64px rgba(0,0,0,0.3)',
          position: 'relative',
        }}>
          <div style={{
            display: 'flex', justifyContent: 'space-between', alignItems: 'center',
            padding: '18px 24px', borderBottom: '1.5px solid var(--border)',
            borderRadius: 'var(--r-xl) var(--r-xl) 0 0',
          }}>
            <h3 style={{ fontSize: 18, fontWeight: 800 }}>{title}</h3>
            <button onClick={onClose} style={{ background: 'var(--bg3)', border: 'none', borderRadius: 8, width: 32, height: 32, cursor: 'pointer', fontSize: 16, color: 'var(--text2)', display: 'flex', alignItems: 'center', justifyContent: 'center', flexShrink: 0 }}>✕</button>
          </div>
          <div style={{ padding: 24 }}>{children}</div>
        </div>
      </div>
    </div>,
    document.body
  )
}

export function PageHeader({ title, sub, actions }) {
  return (
    <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-end', marginBottom: 28, flexWrap: 'wrap', gap: 16 }}>
      <div>
        <h1 style={{ fontSize: 26, fontWeight: 900, letterSpacing: -0.5, color: 'var(--ink)' }}>{title}</h1>
        {sub && <p style={{ color: 'var(--text2)', marginTop: 3, fontSize: 14, fontWeight: 500 }}>{sub}</p>}
      </div>
      {actions && <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>{actions}</div>}
    </div>
  )
}

export function StatCard({ label, value, sub, color = 'var(--accent)', icon }) {
  return (
    <Card style={{ padding: '20px 24px' }}>
      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start' }}>
        <div>
          <div style={{ fontSize: 11, fontWeight: 700, color: 'var(--text3)', letterSpacing: 1.5, textTransform: 'uppercase', marginBottom: 8 }}>{label}</div>
          <div style={{ fontSize: 28, fontWeight: 900, color, lineHeight: 1, fontFamily: 'var(--mono)' }}>{value}</div>
          {sub && <div style={{ color: 'var(--text2)', fontSize: 12, fontWeight: 600, marginTop: 6 }}>{sub}</div>}
        </div>
        {icon && <div style={{ width: 44, height: 44, borderRadius: 12, background: color + '15', display: 'flex', alignItems: 'center', justifyContent: 'center', fontSize: 22 }}>{icon}</div>}
      </div>
    </Card>
  )
}

export function Empty({ icon = '📭', title, sub }) {
  return (
    <div style={{ textAlign: 'center', padding: '60px 20px' }}>
      <div style={{ fontSize: 52, marginBottom: 12 }}>{icon}</div>
      <div style={{ fontSize: 17, fontWeight: 800, color: 'var(--text2)', marginBottom: 6 }}>{title}</div>
      {sub && <div style={{ fontSize: 13, color: 'var(--text3)', fontWeight: 500 }}>{sub}</div>}
    </div>
  )
}

export function Table({ columns, rows, onRowClick, emptyMsg = 'No data', loading }) {
  if (loading) return <div style={{ padding: 40, display: 'flex', justifyContent: 'center' }}><Spinner size={28} /></div>
  return (
    <div style={{ overflowX: 'auto' }}>
      <table style={{ width: '100%', borderCollapse: 'collapse', fontSize: 14 }}>
        <thead>
          <tr>{columns.map(col => (
            <th key={col.key} style={{ padding: '10px 16px', textAlign: col.right ? 'right' : 'left', color: 'var(--text3)', fontSize: 11, fontWeight: 700, letterSpacing: 1, textTransform: 'uppercase', borderBottom: '2px solid var(--border)', whiteSpace: 'nowrap' }}>{col.label}</th>
          ))}</tr>
        </thead>
        <tbody>
          {rows.length === 0 && <tr><td colSpan={columns.length} style={{ padding: '40px 16px', textAlign: 'center', color: 'var(--text3)', fontWeight: 600 }}>{emptyMsg}</td></tr>}
          {rows.map((row, i) => (
            <tr key={row.id || i} onClick={() => onRowClick && onRowClick(row)}
              style={{ borderBottom: '1px solid var(--border)', cursor: onRowClick ? 'pointer' : undefined, transition: 'background 0.1s' }}
              onMouseEnter={e => { if (onRowClick) e.currentTarget.style.background = 'var(--bg3)' }}
              onMouseLeave={e => { e.currentTarget.style.background = 'transparent' }}
            >
              {columns.map(col => (
                <td key={col.key} style={{ padding: '13px 16px', textAlign: col.right ? 'right' : 'left', color: col.dim ? 'var(--text2)' : 'var(--text)', fontFamily: col.mono ? 'var(--mono)' : undefined, fontSize: col.mono ? 13 : 14, fontWeight: col.bold ? 700 : 500, whiteSpace: col.nowrap ? 'nowrap' : undefined }}>
                  {col.render ? col.render(row) : row[col.key]}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}
