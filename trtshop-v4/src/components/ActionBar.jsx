// Visible action buttons bar shown at the top of every detail modal
export default function ActionBar({ actions }) {
  return (
    <div style={{
      display: 'flex', gap: 8, flexWrap: 'wrap',
      padding: '10px 14px', marginBottom: 16,
      background: 'var(--bg3)', borderRadius: 10,
      border: '1.5px solid var(--border)',
    }}>
      {actions.map((a, i) => a && (
        <button key={i} onClick={a.onClick} disabled={a.disabled}
          style={{
            display: 'flex', alignItems: 'center', gap: 6,
            padding: '8px 16px', borderRadius: 8, cursor: a.disabled ? 'not-allowed' : 'pointer',
            border: `2px solid ${a.color || 'var(--border)'}`,
            background: a.filled ? (a.color || 'var(--accent)') : (a.color ? a.color + '15' : 'var(--bg2)'),
            color: a.filled ? '#fff' : (a.color || 'var(--text)'),
            fontSize: 13, fontWeight: 800, fontFamily: 'var(--font)',
            opacity: a.disabled ? 0.5 : 1,
          }}>
          {a.icon} {a.label}
        </button>
      ))}
    </div>
  )
}
