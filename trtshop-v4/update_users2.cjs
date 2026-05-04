const fs = require('fs');

let content = fs.readFileSync('src/pages/Users.jsx', 'utf-8');

// 1. State changes
content = content.replace(
  "const [users,    setUsers]    = useState([])",
  "const [users,    setUsers]    = useState([])\n  const [registers, setRegisters] = useState([])"
);
content = content.replace(
  "const [search,   setSearch]   = useState('')",
  "const [search,   setSearch]   = useState('')\n  const [regModal, setRegModal] = useState(false)\n  const [editReg,  setEditReg]  = useState(null)\n  const [regForm,  setRegForm]  = useState({ register_name: '', is_active: true })\n  const [savingReg, setSavingReg] = useState(false)"
);

// 2. Fetch changes
const fetch_old = "  async function fetchData() {\n    setLoading(true)\n    const { data } = await supabase\n      .from('profiles')\n      .select('*')\n      .order('username')\n    if (data) setUsers(data)\n    setLoading(false)\n  }\n\n  useEffect(() => {\n    fetchData()\n  }, [])";

const fetch_new = "  async function fetchData() {\n    setLoading(true)\n    const { data } = await supabase\n      .from('profiles')\n      .select('*')\n      .order('username')\n    if (data) setUsers(data)\n    setLoading(false)\n  }\n  \n  async function fetchRegisters() {\n    const { data } = await supabase\n      .from('store_registers')\n      .select('*')\n      .order('register_name')\n    if (data) setRegisters(data)\n  }\n\n  useEffect(() => {\n    fetchData()\n    fetchRegisters()\n  }, [])";
content = content.replace(fetch_old, fetch_new);

// 3. Add Register handlers
const handlers_new = "  function openAddReg() {\n    setEditReg(null)\n    setRegForm({ register_name: '', is_active: true })\n    setRegModal(true)\n  }\n\n  function openEditReg(r) {\n    setEditReg(r)\n    setRegForm({ register_name: r.register_name, is_active: r.is_active })\n    setRegModal(true)\n  }\n\n  async function handleSaveReg(e) {\n    if (e) e.preventDefault()\n    if (!regForm.register_name.trim()) return toast.error('Register name is required')\n    setSavingReg(true)\n    try {\n      if (editReg) {\n        const { error } = await supabase.from('store_registers')\n          .update({ register_name: regForm.register_name.trim(), is_active: regForm.is_active })\n          .eq('id', editReg.id)\n        if (error) throw error\n        toast.success('Register updated')\n      } else {\n        const { error } = await supabase.from('store_registers')\n          .insert({ register_name: regForm.register_name.trim(), is_active: regForm.is_active })\n        if (error) throw error\n        toast.success('Register created')\n      }\n      setRegModal(false)\n      fetchRegisters()\n    } catch (err) {\n      toast.error(err.message)\n    } finally {\n      setSavingReg(false)\n    }\n  }\n\n  // == End Handlers ==\n";
content = content.replace('      setDeleting(false)\n    }\n  }', '      setDeleting(false)\n    }\n  }\n\n' + handlers_new);

// 4. JSX changes
const ui_old = '    <div className="fade-up" style={{ padding: \'32px 36px\' }}>\n      <PageHeader\n        title="User Management"\n        sub="Manage staff accounts, roles, and access"\n        actions={<Btn onClick={openAdd} icon="⊕">Add User</Btn>}\n      />';

const ui_new = '    <div className="fade-up" style={{ padding: \'32px 36px\', display: \'flex\', gap: 24, flexWrap: \'wrap\' }}>\n      \n      {/* USERS SECTION */}\n      <div style={{ flex: 2, minWidth: 400 }}>\n      <PageHeader\n        title="User Management"\n        sub="Manage staff accounts, roles, and access"\n        actions={<Btn onClick={openAdd} icon="⊕">Add User</Btn>}\n      />';
content = content.replace(ui_old, ui_new);

const tables_end_old = "      {/* MODAL */}";
const tables_end_new = "      </div>\n\n      {/* REGISTERS SECTION */}\n      <div style={{ flex: 1, minWidth: 300 }}>\n      <PageHeader\n        title=\"Cash Registers\"\n        sub=\"Manage physical counters\"\n        actions={<Btn onClick={openAddReg} icon=\"⊕\">Add Register</Btn>}\n      />\n      <Card style={{ marginTop: 24 }}>\n        <Table\n          columns={[\n            { key: 'register_name', label: 'Name', bold: true },\n            { key: 'is_active',     label: 'Status', render: r => (\n              <Badge color={r.is_active ? 'var(--green)' : 'var(--text3)'} bg={r.is_active ? '#d1fae5' : '#f3f4f6'}>\n                {r.is_active ? 'Active' : 'Inactive'}\n              </Badge>\n            )},\n            { key: 'actions',       label: '',        align: 'right', render: r => (\n              <Btn variant=\"outlined\" onClick={() => openEditReg(r)}>Edit</Btn>\n            )}\n          ]}\n          data={registers}\n        />\n      </Card>\n      </div>\n\n      {/* REGISTERS MODAL */}\n      {regModal && (\n        <Modal title={editReg ? 'Edit Register' : 'New Register'} onClose={() => setRegModal(false)}>\n          <form onSubmit={handleSaveReg}>\n            <Input\n              label=\"Register Name\"\n              value={regForm.register_name}\n              onChange={e => setRegForm({ ...regForm, register_name: e.target.value })}\n              placeholder=\"e.g. Counter 3\"\n              disabled={savingReg}\n            />\n            <div style={{ marginBottom: 20 }}>\n              <label style={{ display: 'flex', alignItems: 'center', gap: 8, cursor: 'pointer', fontSize: 14 }}>\n                <input\n                  type=\"checkbox\"\n                  checked={regForm.is_active}\n                  onChange={e => setRegForm({ ...regForm, is_active: e.target.checked })}\n                  disabled={savingReg}\n                />\n                Active\n              </label>\n            </div>\n            <div style={{ display: 'flex', gap: 12, justifyContent: 'flex-end', marginTop: 24 }}>\n              <Btn type=\"button\" variant=\"outlined\" onClick={() => setRegModal(false)} disabled={savingReg}>Cancel</Btn>\n              <Btn type=\"submit\" disabled={savingReg}>\n                {savingReg ? <span style={{fontSize: 14}}>Saving...</span> : 'Save Register'}\n              </Btn>\n            </div>\n          </form>\n        </Modal>\n      )}\n\n      {/* MODAL */}";
content = content.replace(tables_end_old, tables_end_new);

fs.writeFileSync('src/pages/Users.jsx', content);
console.log('Update Complete');
