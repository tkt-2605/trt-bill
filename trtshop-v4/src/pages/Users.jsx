// src/pages/Users.jsx
// Staff user management (admin only).
//
// v3 CHANGE vs old code:
//   OLD: direct INSERT/UPDATE into `users` table with plaintext password_hash field.
//   NEW: calls manage_staff_user() RPC which:
//        • hashes password with pgcrypto bcrypt (gen_salt('bf',10))
//        • writes to `profiles` table (linked to Supabase auth.users via UUID)
//        • returns the profile row on success
//
// The admin cannot delete themselves. Deactivating a user blocks login
// (verify_user_credentials checks is_active = true).

import { useState, useEffect } from 'react'
import { supabase } from '../lib/supabase'
import { Card, Table, Btn, PageHeader, Modal, Spinner, Badge, Input, Select } from '../components/UI'
import { useAuth } from '../store/authStore'
import toast from 'react-hot-toast'

const ROLE_COLORS = {
  admin:         { color: 'var(--purple)', bg: '#ede9fe' },
  cashier:       { color: 'var(--blue)',   bg: '#dbeafe' },
  stock_manager: { color: 'var(--green)',  bg: '#d1fae5' },
}

const EMPTY_FORM = { username: '', password: '', full_name: '', role: 'cashier', is_active: true }

export default function Users() {
  const { user: me } = useAuth()

  const [users,    setUsers]    = useState([])
  const [registers, setRegisters] = useState([])
  const [loading,  setLoading]  = useState(true)
  const [search,   setSearch]   = useState('')
  const [regModal, setRegModal] = useState(false)
  const [editReg,  setEditReg]  = useState(null)
  const [regForm,  setRegForm]  = useState({ register_name: '', is_active: true })
  const [savingReg, setSavingReg] = useState(false)
  const [modal,    setModal]    = useState(false)
  const [editUser, setEditUser] = useState(null)   // null = creating, object = editing
  const [saving,   setSaving]   = useState(false)
  const [deleting, setDeleting] = useState(false)
  const [form,     setForm]     = useState(EMPTY_FORM)

  useEffect(() => { load() }, [])

  // ── Data loading ──────────────────────────────────────────────────────────

  async function load() {
    setLoading(true)
    const { data, error } = await supabase
      .from('profiles')
      .select('id, username, full_name, role, is_active, created_at')
      .order('username')
    if (error) toast.error(error.message)
    else setUsers(data || [])
    
    // Also fetch registers
    const { data: regData } = await supabase
      .from('store_registers')
      .select('*')
      .order('register_name')
    if (regData) setRegisters(regData)

    setLoading(false)
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  function openAdd() {
    setEditUser(null)
    setForm(EMPTY_FORM)
    setModal(true)
  }

  function openEdit(u) {
    setEditUser(u)
    setForm({
      username:  u.username,
      password:  '',           // blank = keep current password
      full_name: u.full_name || '',
      role:      u.role,
      is_active: u.is_active,
    })
    setModal(true)
  }

  function closeModal() {
    setModal(false)
    setEditUser(null)
  }

  // ── Save (create or update) ───────────────────────────────────────────────
  // Calls manage_staff_user RPC — never writes plaintext passwords from frontend.

  async function handleSave(e) {
    if (e) e.preventDefault()

    if (!form.username.trim()) {
      toast.error('Username is required')
      return
    }
    if (!editUser && !form.password) {
      toast.error('Password is required for new users')
      return
    }
    if (form.password && form.password.length < 6) {
      toast.error('Password must be at least 6 characters')
      return
    }

    setSaving(true)
    try {
      const payload = {
        p_username:  form.username.trim().toLowerCase(),
        p_full_name: form.full_name.trim() || null,
        p_role:      form.role,
        p_is_active: form.is_active,
      }

      // Only include password fields if provided
      if (form.password) {
        payload.p_password = form.password
      }

      if (editUser) {
        // Update existing: include the ID so RPC knows which row
        payload.p_id = editUser.id
        const { error } = await supabase.rpc('update_staff_user', payload)
        if (error) throw error
        toast.success('User updated')
      } else {
        // Create new
        const { error } = await supabase.rpc('create_staff_user', payload)
        if (error) throw error
        toast.success('User created')
      }

      closeModal()
      load()
    } catch (err) {
      // Surface friendly messages for known constraint violations
      const msg = err.message || ''
      if (msg.includes('unique') || msg.includes('duplicate')) {
        toast.error('Username already exists')
      } else {
        toast.error(msg || 'Save failed')
      }
    } finally {
      setSaving(false)
    }
  }

  // ── Soft-delete (deactivate) ──────────────────────────────────────────────
  // We never hard-delete users — they may be referenced in bills/audit logs.
  // Deactivating blocks login without destroying history.

  async function handleDeactivate() {
    if (!editUser) return
    if (editUser.id === me?.id) {
      toast.error("You cannot deactivate your own account")
      return
    }
    if (!window.confirm(`Deactivate ${editUser.username}? They will no longer be able to log in.`)) return

    setDeleting(true)
    try {
      const { error } = await supabase.rpc('update_staff_user', {
        p_id:        editUser.id,
        p_username:  editUser.username,
        p_full_name: editUser.full_name || null,
        p_role:      editUser.role,
        p_is_active: false,
      })
      if (error) throw error
      toast.success(`${editUser.username} deactivated`)
      closeModal()
      load()
    } catch (err) {
      toast.error(err.message || 'Deactivation failed')
    } finally {
      setDeleting(false)
    }
  }

  // ── Cash Registers  ────────────────────────────────────────────────────────

  function openAddReg() {
    setEditReg(null)
    setRegForm({ register_name: '', is_active: true })
    setRegModal(true)
  }

  function openEditReg(r) {
    setEditReg(r)
    setRegForm({ register_name: r.register_name, is_active: r.is_active })
    setRegModal(true)
  }

  async function handleSaveReg(e) {
    if (e) e.preventDefault()
    if (!regForm.register_name.trim()) return toast.error('Register name is required')
    setSavingReg(true)
    try {
      if (editReg) {
        const { error } = await supabase.from('store_registers')
          .update({ register_name: regForm.register_name.trim(), is_active: regForm.is_active })
          .eq('id', editReg.id)
        if (error) throw error
        toast.success('Register updated')
      } else {
        const { error } = await supabase.from('store_registers')
          .insert({ register_name: regForm.register_name.trim(), is_active: regForm.is_active })
        if (error) throw error
        toast.success('Register created')
      }
      setRegModal(false)
      load() // Reloads both users and registers
    } catch (err) {
      toast.error(err.message)
    } finally {
      setSavingReg(false)
    }
  }

  // ── Filtered list ─────────────────────────────────────────────────────────

  const filtered = users.filter(u =>
    u.username.toLowerCase().includes(search.toLowerCase()) ||
    (u.full_name && u.full_name.toLowerCase().includes(search.toLowerCase()))
  )

  // ── Render ────────────────────────────────────────────────────────────────

  return (
    <div className="fade-up" style={{ padding: '32px 36px', display: 'flex', gap: 24, flexWrap: 'wrap' }}>
      
      {/* USERS SECTION */}
      <div style={{ flex: 2, minWidth: 400 }}>
        <PageHeader
          title="User Management"
          sub="Manage staff accounts, roles, and access"
          actions={<Btn onClick={openAdd} icon="⊕">Add User</Btn>}
        />

        <div style={{ marginBottom: 24 }}>
          <Input
            placeholder="Search by username or name…"
            value={search}
            onChange={e => setSearch(e.target.value)}
          />
        </div>

        <Card>
          <Table
            loading={loading}
            columns={[
              { key: 'username',  label: 'Username',  bold: true },
              { key: 'full_name', label: 'Full Name',  render: r => r.full_name || <span style={{ color: 'var(--text3)' }}>—</span> },
              { key: 'role',      label: 'Role',       render: r => {
                const rc = ROLE_COLORS[r.role] || {}
                return (
                  <Badge color={rc.color || 'var(--text2)'} bg={rc.bg}>
                    {r.role.replace('_', ' ')}
                  </Badge>
                )
              }},
              { key: 'status',    label: 'Status',     render: r => (
                <Badge color={r.is_active ? 'var(--green)' : 'var(--red)'}>
                  {r.is_active ? 'Active' : 'Inactive'}
                </Badge>
              )},
              { key: 'actions',   label: '',  right: true, render: r => (
                <Btn variant="ghost" size="sm" onClick={() => openEdit(r)}>Edit</Btn>
              )},
            ]}
            rows={filtered}
            emptyMsg="No users found"
          />
        </Card>
      </div>

      {/* REGISTERS SECTION */}
      <div style={{ flex: 1, minWidth: 300 }}>
        <PageHeader
          title="Cash Registers"
          sub="Manage physical counters"
          actions={<Btn onClick={openAddReg} icon="⊕">Add Register</Btn>}
        />
        <Card style={{ marginTop: 24 }}>
          <Table
            columns={[
              { key: 'register_name', label: 'Name', bold: true },
              { key: 'is_active',     label: 'Status', render: r => (
                <Badge color={r.is_active ? 'var(--green)' : 'var(--text3)'} bg={r.is_active ? '#d1fae5' : '#f3f4f6'}>
                  {r.is_active ? 'Active' : 'Inactive'}
                </Badge>
              )},
              { key: 'actions',       label: '',        right: true, render: r => (
                <Btn variant="ghost" size="sm" onClick={() => openEditReg(r)}>Edit</Btn>
              )}
            ]}
            rows={registers}
            emptyMsg="No registers found"
          />
        </Card>
      </div>

      {/* Add / Edit User Modal */}
      <Modal
        open={modal}
        title={editUser ? `Edit — ${editUser.username}` : 'Add New User'}
        onClose={closeModal}
        width={480}
      >
        <form onSubmit={handleSave} style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>

          <Input
            label="Username"
            value={form.username}
            onChange={e => setForm({ ...form, username: e.target.value.toLowerCase().replace(/\s/g, '') })}
            placeholder="e.g. john_doe"
            autoFocus={!editUser}
          />

          <Input
            label="Full Name"
            value={form.full_name}
            onChange={e => setForm({ ...form, full_name: e.target.value })}
            placeholder="e.g. John Doe"
          />

          <Input
            label={editUser ? 'New Password (leave blank to keep current)' : 'Password'}
            type="password"
            value={form.password}
            onChange={e => setForm({ ...form, password: e.target.value })}
            placeholder={editUser ? '••••••••' : 'Min. 6 characters'}
          />

          <Select
            label="Role"
            value={form.role}
            onChange={e => setForm({ ...form, role: e.target.value })}
            options={[
              { value: 'admin',         label: 'Admin — Full access' },
              { value: 'cashier',       label: 'Cashier — Billing & customers' },
              { value: 'stock_manager', label: 'Stock Manager — Inventory & purchasing' },
            ]}
          />

          {/* Active toggle — shown only on edit, disabled for self */}
          {editUser && (
            <label style={{
              display: 'flex', alignItems: 'center', gap: 10,
              cursor: me?.id === editUser.id ? 'not-allowed' : 'pointer',
              opacity: me?.id === editUser.id ? 0.6 : 1,
              padding: '10px 14px', background: 'var(--bg)', borderRadius: 10,
              border: '2px solid var(--border)',
            }}>
              <input
                type="checkbox"
                disabled={me?.id === editUser.id}
                checked={form.is_active}
                onChange={e => setForm({ ...form, is_active: e.target.checked })}
                style={{ width: 16, height: 16, cursor: 'inherit' }}
              />
              <div>
                <div style={{ fontSize: 14, fontWeight: 700, color: 'var(--ink)' }}>Account Active</div>
                {me?.id === editUser.id && (
                  <div style={{ fontSize: 11, color: 'var(--red)', fontWeight: 600 }}>
                    You cannot deactivate your own account.
                  </div>
                )}
              </div>
            </label>
          )}

          {/* Footer buttons */}
          <div style={{ display: 'flex', justifyContent: 'space-between', marginTop: 8, gap: 12 }}>
            <div>
              {editUser && me?.id !== editUser.id && editUser.is_active && (
                <Btn
                  variant="danger" size="sm"
                  loading={deleting}
                  onClick={handleDeactivate}
                  type="button"
                >
                  Deactivate
                </Btn>
              )}
            </div>
            <div style={{ display: 'flex', gap: 12 }}>
              <Btn variant="ghost" onClick={closeModal} type="button">Cancel</Btn>
              <Btn loading={saving} type="submit">
                {editUser ? 'Save Changes' : 'Create User'}
              </Btn>
            </div>
          </div>
        </form>
      </Modal>

      {/* REGISTERS MODAL */}
      <Modal open={regModal} title={editReg ? 'Edit Register' : 'New Register'} onClose={() => setRegModal(false)} width={400}>
        <form onSubmit={handleSaveReg} style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
          <Input
            label="Register Name"
            value={regForm.register_name}
            onChange={e => setRegForm({ ...regForm, register_name: e.target.value })}
            placeholder="e.g. Counter 3"
            disabled={savingReg}
          />
          <div style={{ marginTop: 8 }}>
            <label style={{ display: 'flex', alignItems: 'center', gap: 8, cursor: 'pointer', fontSize: 14 }}>
              <input
                type="checkbox"
                checked={regForm.is_active}
                onChange={e => setRegForm({ ...regForm, is_active: e.target.checked })}
                disabled={savingReg}
                style={{ width: 16, height: 16 }}
              />
              Active
            </label>
          </div>
          <div style={{ display: 'flex', gap: 12, justifyContent: 'flex-end', marginTop: 16 }}>
            <Btn type="button" variant="ghost" onClick={() => setRegModal(false)} disabled={savingReg}>Cancel</Btn>
            <Btn type="submit" disabled={savingReg}>
              {savingReg ? 'Saving...' : 'Save Register'}
            </Btn>
          </div>
        </form>
      </Modal>
    </div>
  )
}
