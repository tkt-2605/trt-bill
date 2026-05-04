import { useState } from 'react'
import { createPortal } from 'react-dom'

export const fmt = (n) => '₹' + (parseFloat(n)||0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })

export function Spinner({ size = 20, color = 'var(--accent)' }) {
  return <div style={{ width: size, height: size, border: `2px solid ${color}22`, borderTopColor: color, borderRadius: '50%', animation: 'spin 0.7s linear infinite', display: 'inline-block', flexShrink: 0 }} />
}

export function Card({ children, style, onClick, className }) {
  return (
    <div className={className} onClick={onClick} style={{
      background: 'var(--bg2)', border: '1px solid var(--border)',
      borderRadius: 'var(--r-lg)', overflow: 'hidden',
      boxShadow: 'var(--shadow-sm)', ...style,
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
    sm:  { padding: '4px 10px', fontSize: '0.8125rem', borderRadius: 'var(--r)' },
    md:  { padding: '7px 14px', fontSize: '0.875rem', borderRadius: 'var(--r)' },
    lg:  { padding: '10px 20px', fontSize: '0.875rem', borderRadius: 'var(--r)' },
    xl:  { padding: '14px 24px', fontSize: '1rem', borderRadius: 'var(--r)' },
  }
  const variants = {
    primary: { background: 'var(--accent)',  color: '#fff', border: 'none' },
    success: { background: 'var(--green-bg)', color: 'var(--green)', border: '1px solid rgba(22,163,74,0.2)' },
    danger:  { background: 'var(--red-bg)', color: 'var(--red)', border: '1px solid rgba(220,38,38,0.2)' },
    ghost:   { background: 'transparent', color: 'var(--text2)', border: '1px solid var(--border)' },
    outline: { background: 'transparent', color: 'var(--accent)', border: '1px solid var(--accent-border)' },
    amber:   { background: 'var(--amber-bg)', color: 'var(--amber)', border: '1px solid rgba(180,83,9,0.2)' },
    soft:    { background: 'var(--bg3)', color: 'var(--text2)', border: '1px solid var(--border)' },
  }
  return (
    <button type={type} onClick={onClick} disabled={disabled || loading} style={{
      ...sizes[size], ...variants[variant], fontFamily: 'var(--font)', fontWeight: 500, letterSpacing: 0,
      cursor: (disabled || loading) ? 'not-allowed' : 'pointer',
      opacity: disabled ? 0.5 : 1, lineHeight: 1.4,
      display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: 5, whiteSpace: 'nowrap',
      transition: 'all 0.13s', ...style,
    }}
      onMouseEnter={e => { if (!disabled && !loading && variant === 'primary') e.currentTarget.style.background = 'var(--accent-hover)' }}
      onMouseLeave={e => { if (!disabled && !loading && variant === 'primary') e.currentTarget.style.background = 'var(--accent)' }}
    >
      {loading ? <Spinner size={16} color="currentColor" /> : children}
    </button>
  )
}

const inputBaseProps = (focus) => ({
  background: 'var(--bg2)',
  border: `1px solid ${focus ? 'var(--accent)' : 'var(--border)'}`,
  borderRadius: 'var(--r)',
  color: 'var(--text)', 
  fontFamily: 'var(--font)',
  outline: 'none', transition: 'border-color 0.13s, box-shadow 0.13s',
  lineHeight: 1.4,
  boxShadow: focus ? '0 0 0 3px var(--accent-dim)' : 'none'
})

export function Input({ label, value, onChange, type = 'text', placeholder, style, step, min, max, autoFocus, onKeyDown, suffix, large }) {
  const [focus, setFocus] = useState(false)
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 4, ...style }}>
      {label && <label style={{ display: 'block', fontSize: '0.75rem', fontWeight: 500, color: 'var(--text2)', letterSpacing: '0.01em' }}>{label}</label>}
      <div style={{ position: 'relative' }}>
        <input
          type={type} value={value} onChange={onChange}
          placeholder={placeholder} step={step} min={min} max={max}
          autoFocus={autoFocus} onKeyDown={onKeyDown}
          onFocus={() => setFocus(true)} onBlur={() => setFocus(false)}
          style={{
            ...inputBaseProps(focus),
            padding: large ? '10px 14px' : '7px 10px',
            fontSize: large ? '1rem' : '0.875rem',
            fontFamily: type === 'number' ? 'var(--mono)' : 'var(--font)',
            width: '100%',
            fontWeight: 500,
            paddingRight: suffix ? 48 : undefined,
          }}
        />
        {suffix && <span style={{ position: 'absolute', right: 10, top: '50%', transform: 'translateY(-50%)', color: 'var(--text3)', fontSize: '0.8125rem' }}>{suffix}</span>}
      </div>
    </div>
  )
}

export function Select({ label, value, onChange, options, style, large }) {
  const [focus, setFocus] = useState(false)
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 4, ...style }}>
      {label && <label style={{ display: 'block', fontSize: '0.75rem', fontWeight: 500, color: 'var(--text2)', letterSpacing: '0.01em' }}>{label}</label>}
      <select value={value} onChange={onChange} style={{
        ...inputBaseProps(focus),
        padding: large ? '10px 14px' : '7px 10px',
        fontSize: large ? '1rem' : '0.875rem',
        fontWeight: 500,
        width: '100%', cursor: 'pointer',
      }}
        onFocus={() => setFocus(true)} onBlur={() => setFocus(false)}
      >
        {options.map(o => <option key={o.value} value={o.value}>{o.label}</option>)}
      </select>
    </div>
  )
}

export function Badge({ children, color = 'gray', bg }) {
  const map = {
    green:  { bg: 'var(--green-bg)',  text: 'var(--green)',  border: 'rgba(22,163,74,0.2)' },
    red:    { bg: 'var(--red-bg)',    text: 'var(--red)',    border: 'rgba(220,38,38,0.2)' },
    orange: { bg: 'var(--accent-dim)', text: 'var(--accent)', border: 'var(--accent-border)' },
    blue:   { bg: 'var(--blue-bg)',   text: 'var(--blue)',   border: 'rgba(29,78,216,0.2)' },
    purple: { bg: 'rgba(109,40,217,0.07)', text: 'var(--purple)', border: 'rgba(109,40,217,0.2)' },
    gold:   { bg: 'var(--amber-bg)',   text: 'var(--amber)',   border: 'rgba(180,83,9,0.2)' },
    gray:   { bg: 'var(--bg3)',   text: 'var(--text2)',  border: 'var(--border)' },
  }
  
  let c = map.gray
  if (color === 'var(--accent)') c = map.orange;
  else if (color === 'var(--green)') c = map.green;
  else if (color === 'var(--red)') c = map.red;
  else if (color === 'var(--amber)') c = map.gold;
  else if (color === 'var(--blue)') c = map.blue;
  else if (color === 'var(--text2)') c = map.gray;

  return (
    <span style={{
      display: 'inline-block', padding: '2px 8px', borderRadius: 5,
      fontSize: '0.75rem', fontWeight: 500, lineHeight: 1.5,
      background: bg || c.bg, color: color.startsWith('var') ? c.text : color, border: `1px solid ${c.border}`,
      fontFamily: 'var(--font)',
    }}>{children}</span>
  )
}

export function Modal({ open, onClose, title, children, width = 500 }) {
  if (!open) return null
  return createPortal(
    <div onClick={e => e.target === e.currentTarget && onClose()} style={{
      position: 'fixed', inset: 0, zIndex: 9000,
      background: 'rgba(20,19,17,0.55)', backdropFilter: 'blur(4px)',
      display: 'flex', alignItems: 'center', justifyContent: 'center', padding: '24px 16px',
    }}>
      <div onClick={e => e.stopPropagation()} style={{
        position: 'relative', background: 'var(--bg2)', border: '1px solid var(--border)', borderRadius: 14,
        width: '100%', maxWidth: width, padding: '28px 28px 24px',
        boxShadow: '0 20px 60px rgba(0,0,0,0.18), 0 4px 16px rgba(0,0,0,0.10)',
        animation: 'pop 0.18s cubic-bezier(0.22,1,0.36,1)',
        maxHeight: 'calc(100vh - 80px)', overflowY: 'auto'
      }}>
        <button onClick={onClose} style={{
          position: 'absolute', top: 16, right: 16, background: 'var(--bg3)', border: '1px solid var(--border)',
          color: 'var(--text2)', borderRadius: 6, width: 28, height: 28, cursor: 'pointer', display: 'flex', alignItems: 'center',
          justifyContent: 'center', fontSize: '0.85rem', transition: 'background 0.12s'
        }} onMouseEnter={e => e.currentTarget.style.background = 'var(--bg4)'} onMouseLeave={e => e.currentTarget.style.background = 'var(--bg3)'}>✕</button>
        <h2 style={{ fontSize: '1.0625rem', fontWeight: 500, color: 'var(--text)', marginBottom: 20, lineHeight: 1.3, paddingRight: 32 }}>{title}</h2>
        {children}
      </div>
    </div>,
    document.body
  )
}

export function PageHeader({ title, sub, actions }) {
  return (
    <div style={{ display: 'flex', alignItems: 'flex-start', justifyContent: 'space-between', marginBottom: 20 }}>
      <div>
        <h1 style={{ fontSize: '1.375rem', fontWeight: 600, color: 'var(--text)', letterSpacing: '-0.01em', lineHeight: 1.2 }}>{title}</h1>
        {sub && <p style={{ fontSize: '0.8125rem', color: 'var(--text2)', marginTop: 3 }}>{sub}</p>}
      </div>
      {actions && <div style={{ flexShrink: 0, display: 'flex', gap: 8 }}>{actions}</div>}
    </div>
  )
}

export function StatCard({ label, value, sub, color = 'var(--text)', icon }) {
  return (
    <div style={{
      background: 'var(--bg2)', border: '1px solid var(--border)',
      borderRadius: 'var(--r-lg)', padding: '16px 18px',
      boxShadow: 'var(--shadow-sm)', display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start'
    }}>
      <div>
        <div style={{ fontSize: '0.7rem', fontWeight: 500, textTransform: 'uppercase', letterSpacing: '0.07em', color: 'var(--text3)', marginBottom: 8 }}>{label}</div>
        <div style={{ fontSize: '1.5rem', fontWeight: 500, lineHeight: 1.2, color: color === 'var(--accent)' ? 'var(--text)' : color, letterSpacing: '-0.01em' }}>{value}</div>
        {sub && <div style={{ fontSize: '0.8rem', color: 'var(--text2)', marginTop: 4 }}>{sub}</div>}
      </div>
      {icon && <div style={{ width: 36, height: 36, borderRadius: 8, background: color + '15', color, display: 'flex', alignItems: 'center', justifyContent: 'center', fontSize: 18 }}>{icon}</div>}
    </div>
  )
}

export function Empty({ icon = '📭', title, sub }) {
  return (
    <div style={{ textAlign: 'center', padding: '48px 20px', color: 'var(--text3)' }}>
      <div style={{ fontSize: '1.75rem', marginBottom: 8, opacity: 0.35 }}>{icon}</div>
      <div style={{ fontSize: '0.875rem', fontWeight: 500, color: 'var(--text2)', marginBottom: 4 }}>{title}</div>
      {sub && <p style={{ fontSize: '0.875rem' }}>{sub}</p>}
    </div>
  )
}

export function Table({ columns, rows, onRowClick, emptyMsg = 'No data', loading }) {
  if (loading) return <div style={{ padding: 40, display: 'flex', justifyContent: 'center' }}><Spinner size={28} /></div>
  return (
    <div style={{ overflowX: 'auto' }}>
      <table style={{ width: '100%', borderCollapse: 'collapse' }}>
        <thead>
          <tr>{columns.map(col => (
            <th key={col.key} style={{ padding: '8px 16px', textAlign: col.right ? 'right' : 'left', fontSize: '0.75rem', fontWeight: 500, textTransform: 'uppercase', letterSpacing: '0.06em', color: 'var(--text3)', background: 'var(--bg3)', borderBottom: '1px solid var(--border)', whiteSpace: 'nowrap' }}>{col.label}</th>
          ))}</tr>
        </thead>
        <tbody>
          {rows.length === 0 && <tr><td colSpan={columns.length} style={{ padding: '40px 16px', textAlign: 'center', color: 'var(--text3)' }}>{emptyMsg}</td></tr>}
          {rows.map((row, i) => (
            <tr key={row.id || i} onClick={() => onRowClick && onRowClick(row)}
              style={{ borderBottom: '1px solid var(--border)', cursor: onRowClick ? 'pointer' : undefined, transition: 'background 0.1s' }}
              onMouseEnter={e => { if (onRowClick) e.currentTarget.style.background = 'var(--bg3)' }}
              onMouseLeave={e => { e.currentTarget.style.background = 'transparent' }}
            >
              {columns.map(col => (
                <td key={col.key} style={{ padding: '10px 16px', textAlign: col.right ? 'right' : 'left', color: col.dim ? 'var(--text2)' : 'var(--text)', fontFamily: col.mono ? 'var(--mono)' : undefined, fontSize: '0.875rem', verticalAlign: 'middle', whiteSpace: col.nowrap ? 'nowrap' : undefined }}>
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
