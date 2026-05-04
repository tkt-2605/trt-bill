import sys

with open("src/pages/Users.jsx", "r", encoding="utf-8") as f:
    content = f.read()

# 1. State changes
content = content.replace(
    'const [users,    setUsers]    = useState([])',
    '''const [users,    setUsers]    = useState([])
  const [registers, setRegisters] = useState([])'''
)
content = content.replace(
    'const [search,   setSearch]   = useState(\'\')',
    '''const [search,   setSearch]   = useState(\'\')
  const [regModal, setRegModal] = useState(false)
  const [editReg,  setEditReg]  = useState(null)
  const [regForm,  setRegForm]  = useState({ register_name: \'\', is_active: true })
  const [savingReg, setSavingReg] = useState(false)'''
)

# 2. Fetch changes
fetch_old = '''  async function fetchData() {
    setLoading(true)
    const { data } = await supabase
      .from('profiles')
      .select('*')
      .order('username')
    if (data) setUsers(data)
    setLoading(false)
  }

  useEffect(() => {
    fetchData()
  }, [])'''

fetch_new = '''  async function fetchData() {
    setLoading(true)
    const { data } = await supabase
      .from('profiles')
      .select('*')
      .order('username')
    if (data) setUsers(data)
    setLoading(false)
  }
  
  async function fetchRegisters() {
    const { data } = await supabase
      .from('store_registers')
      .select('*')
      .order('register_name')
    if (data) setRegisters(data)
  }

  useEffect(() => {
    fetchData()
    fetchRegisters()
  }, [])'''
content = content.replace(fetch_old, fetch_new)

# 3. Add Register handlers
handlers_new = '''  function openAddReg() {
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
      fetchRegisters()
    } catch (err) {
      toast.error(err.message)
    } finally {
      setSavingReg(false)
    }
  }

  // == End Handlers ==
'''
content = content.replace('      setDeleting(false)\n    }\n  }', '      setDeleting(false)\n    }\n  }\n\n' + handlers_new)


# 4. JSX changes
ui_old = '''    <div className="fade-up" style={{ padding: '32px 36px' }}>
      <PageHeader
        title="User Management"
        sub="Manage staff accounts, roles, and access"
        actions={<Btn onClick={openAdd} icon="⊕">Add User</Btn>}
      />'''

ui_new = '''    <div className="fade-up" style={{ padding: '32px 36px', display: 'flex', gap: 24, flexWrap: 'wrap' }}>
      
      {/* USERS SECTION */}
      <div style={{ flex: 2, minWidth: 400 }}>
      <PageHeader
        title="User Management"
        sub="Manage staff accounts, roles, and access"
        actions={<Btn onClick={openAdd} icon="⊕">Add User</Btn>}
      />'''
content = content.replace(ui_old, ui_new)

# Append at end of main div
tables_end_old = '''      {/* MODAL */}'''
tables_end_new = '''      </div>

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
            { key: 'actions',       label: '',        align: 'right', render: r => (
              <Btn variant="outlined" onClick={() => openEditReg(r)}>Edit</Btn>
            )}
          ]}
          data={registers}
        />
      </Card>
      </div>

      {/* REGISTERS MODAL */}
      {regModal && (
        <Modal title={editReg ? 'Edit Register' : 'New Register'} onClose={() => setRegModal(false)}>
          <form onSubmit={handleSaveReg}>
            <Input
              label="Register Name"
              value={regForm.register_name}
              onChange={e => setRegForm({ ...regForm, register_name: e.target.value })}
              placeholder="e.g. Counter 3"
              disabled={savingReg}
            />
            <div style={{ marginBottom: 20 }}>
              <label style={{ display: 'flex', alignItems: 'center', gap: 8, cursor: 'pointer', fontSize: 14 }}>
                <input
                  type="checkbox"
                  checked={regForm.is_active}
                  onChange={e => setRegForm({ ...regForm, is_active: e.target.checked })}
                  disabled={savingReg}
                />
                Active
              </label>
            </div>
            <div style={{ display: 'flex', gap: 12, justifyContent: 'flex-end', marginTop: 24 }}>
              <Btn type="button" variant="outlined" onClick={() => setRegModal(false)} disabled={savingReg}>Cancel</Btn>
              <Btn type="submit" disabled={savingReg}>
                {savingReg ? <><Spinner size={14}/> Saving...</> : 'Save Register'}
              </Btn>
            </div>
          </form>
        </Modal>
      )}

      {/* MODAL */}'''
content = content.replace(tables_end_old, tables_end_new)

with open("src/pages/Users.jsx", "w", encoding="utf-8") as f:
    f.write(content)
print("Done!")
