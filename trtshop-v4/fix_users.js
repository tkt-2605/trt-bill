const fs = require('fs');
let content = fs.readFileSync('src/pages/Users.jsx', 'utf-8');

const end_old = "      </Modal>\n    </div>\n  )\n}";
const end_new =       </Modal>
      </div>

      {/* REGISTERS SECTION */}
      <div style={{ flex: 1, minWidth: 300 }}>
        <PageHeader
          title="Cash Registers"
          sub="Manage physical counters"
          actions={<Btn onClick={openAddReg} icon="âŠ•">Add Register</Btn>}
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
};

content = content.replace(end_old, end_new);
fs.writeFileSync('src/pages/Users.jsx', content);
console.log('Fixed Users.jsx syntax error');
