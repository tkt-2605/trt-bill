import { createContext, useContext, useState, useRef } from 'react'

const BillingContext = createContext(null)

let _seq = 1
export function newTabId() { return _seq++ }

export function freshBillState() {
  return { 
    items: [], 
    customer: { id: 1, name: 'Walk-in Customer' }, 
    discount: 0, 
    payMethod: 'cash', 
    done: null, 
    loyaltyMode: 'none', 
    pointsUsedInput: '', 
    splitPayments: [],
    replacesBillId: null,
    replacesBillNumber: null,
    replacesBillCash: 0
  }
}

export function BillingProvider({ children }) {
  const [tabs, setTabs] = useState(() => [{ id: newTabId(), label: 'Bill 1', ...freshBillState() }])
  const [activeTabId, setActiveTabId] = useState(() => tabs[0].id)
  // scanKey forces ScanSearchBar remount (re-focus) when switching tabs
  const scanKey = useRef(0)
  const [scanKeyVal, setScanKeyVal] = useState(0)

  function switchTab(id) {
    setActiveTabId(id)
    scanKey.current += 1
    setScanKeyVal(scanKey.current)
  }

  function addTab() {
    const id = newTabId()
    const num = tabs.length + 1
    setTabs(prev => [...prev, { id, label: `Bill ${num}`, ...freshBillState() }])
    switchTab(id)
  }

  function closeTab(tabId) {
    const idx = tabs.findIndex(t => t.id === tabId)
    const newTabs = tabs.filter(t => t.id !== tabId)
    setTabs(newTabs)
    if (activeTabId === tabId) switchTab(newTabs[Math.min(idx, newTabs.length - 1)].id)
  }

  function updateTab(tabId, patchOrFn) {
    setTabs(prev => prev.map(t => {
      if (t.id === tabId) {
        const patch = typeof patchOrFn === 'function' ? patchOrFn(t) : patchOrFn
        return { ...t, ...patch }
      }
      return t
    }))
  }

  const activeTab = tabs.find(t => t.id === activeTabId) || tabs[0]

  return (
    <BillingContext.Provider value={{ tabs, activeTab, activeTabId, scanKeyVal, switchTab, addTab, closeTab, updateTab, setTabs }}>
      {children}
    </BillingContext.Provider>
  )
}

export function useBilling() {
  const ctx = useContext(BillingContext)
  if (!ctx) throw new Error('useBilling must be inside BillingProvider')
  return ctx
}
