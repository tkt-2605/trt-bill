# Frontend Patch v3.2
# Replace these JS functions with the RPC-backed versions below.
# Each change is a drop-in replacement — same signature, same UI behaviour.

# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Bills.jsx
# REPLACE: handleReturn() (the partial-return submit function)
# ─────────────────────────────────────────────────────────────

  async function handleReturn() {
    const toReturn = returnItems.filter(i => parseFloat(i.return_qty) > 0)
    if (!toReturn.length) { toast.error('Enter a return quantity for at least one item'); return }

    for (const item of toReturn) {
      if (parseFloat(item.return_qty) > item.qty) {
        toast.error(`Cannot return more than sold for ${item.products?.name}`)
        return
      }
    }

    setReturnSaving(true)
    try {
      const totalRefund = toReturn.reduce((s, i) =>
        s + parseFloat(i.return_qty) * (i.unit_price || 0), 0)

      // Single atomic RPC — handles bill_returns, bill_return_items,
      // stock restoration, and credit reversal in one transaction.
      const { data: result, error } = await supabase.rpc('return_bill', {
        p_data: {
          bill_id:      returnModal.id,
          operator_id:  user?.id || null,
          notes:        'Manual return',
          items: toReturn.map(i => ({
            bill_item_id:        i.id,
            product_id:          i.product_id,
            qty_returned:        parseFloat(i.return_qty),
            base_units_returned: parseFloat(i.return_qty) * (i.base_units / i.qty),
            refund_amount:       parseFloat(i.return_qty) * i.unit_price,
          })),
        },
      })
      if (error) throw error

      // Cash counter log is best-effort and non-financial — stays in JS.
      if (returnModal.payments?.[0]?.method === 'cash') {
        try {
          await logCashCounterMovement({
            amount:     parseFloat(totalRefund.toFixed(2)),
            direction:  'out',
            sourceType: 'bill_return_refund',
            sourceId:   returnModal.id,
            reference:  returnModal.bill_number,
            meta: {
              bill_number:   returnModal.bill_number,
              refund_amount: parseFloat(totalRefund.toFixed(2)),
              reason:        'Bill return refund',
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Return processed — ₹${totalRefund.toFixed(2)} refund`)
      setReturnModal(null); setReturnItems([]); setSelected(null); loadBills()
    } catch (e) {
      toast.error(e.message || 'Return failed')
    } finally {
      setReturnSaving(false)
    }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Credit.clearBill()
# ─────────────────────────────────────────────────────────────

  async function clearBill(bill) {
    setSaving(true)
    try {
      const { data: result, error } = await supabase.rpc('clear_credit_bill', {
        p_bill_id:     bill.id,
        p_pay_type:    clearPayType,
        p_reference:   clearRef || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Cash counter log — best-effort, non-financial.
      if (clearPayType === 'cash') {
        try {
          await logCashMovement({
            amount:        parseFloat(bill.total_amount),
            direction:     'in',
            sourceType:    'credit_bill_clear',
            sourceId:      bill.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     bill.bill_number,
            meta: {
              bill_number:  bill.bill_number,
              customer_id:  selectedCust.id,
              customer_name: selectedCust.name,
              amount:       parseFloat(bill.total_amount),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Bill ${bill.bill_number} cleared!`)
      setConfirmClear(null); setClearPayType('cash'); setClearRef('')
      await openCust(selectedCust); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Credit.recordPayment()
# ─────────────────────────────────────────────────────────────

  async function recordPayment() {
    const amt = parseFloat(amount)
    if (!amt || amt <= 0) { toast.error('Enter valid amount'); return }
    if (amt > payModal.balance) { toast.error('Amount exceeds outstanding balance'); return }
    setSaving(true)
    try {
      const { data: result, error } = await supabase.rpc('record_credit_payment', {
        p_customer_id: payModal.id,
        p_amount:      amt,
        p_pay_type:    payType,
        p_notes:       notes || null,
        p_reference:   refNum || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Cash counter log — best-effort.
      if (payType === 'cash') {
        try {
          await logCashMovement({
            amount:        parseFloat(amt.toFixed(2)),
            direction:     'in',
            sourceType:    'credit_direct_payment',
            sourceId:      payModal.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              customer_id:   payModal.id,
              customer_name: payModal.name,
              amount:        parseFloat(amt.toFixed(2)),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Payment of ${fmt(amt)} recorded!`)
      setPayModal(null); setAmount(''); setNotes(''); setRefNum(''); setPayType('cash')
      load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Credit.cancelCreditEntry()
# ─────────────────────────────────────────────────────────────

  async function cancelCreditEntry(entry) {
    if (entry.notes?.includes('[REVERSED]')) { toast.error('Already reversed'); return }
    if (!window.confirm(`Reverse this ${entry.entry_type} of ${fmt(entry.amount)}?`)) return
    setSaving(true)
    try {
      const { error } = await supabase.rpc('reverse_credit_entry', {
        p_entry_id:    entry.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error
      toast.success('Entry reversed')
      load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Suppliers.recordPayment()  (the supplier version, ~line 3441)
# ─────────────────────────────────────────────────────────────

  async function recordPayment() {
    const amt = parseFloat(amount)
    if (!amt || amt <= 0) { toast.error('Enter valid amount'); return }
    if (amt > parseFloat(payModal.balance || 0)) {
      toast.error(`Amount exceeds balance owed (${fmt(payModal.balance)})`); return
    }
    setSaving(true)
    try {
      const { error } = await supabase.rpc('record_supplier_payment', {
        p_supplier_id: payModal.id,
        p_amount:      amt,
        p_pay_type:    payType,
        p_notes:       notes || null,
        p_reference:   refNum || null,
        p_operator_id: user?.id || null,
      })
      if (error) throw error

      // Cash counter log — best-effort.
      if (payType === 'cash') {
        try {
          await logCashMovement({
            amount:        parseFloat(amt.toFixed(2)),
            direction:     'out',
            sourceType:    'supplier_payment',
            sourceId:      payModal.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              supplier_id:   payModal.id,
              supplier_name: payModal.name,
              amount:        parseFloat(amt.toFixed(2)),
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`Payment of ${fmt(amt)} recorded`)
      setPayModal(null); setAmount(''); setNotes(''); setPayType('cash'); setRefNum(''); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Suppliers.cancelSupplierEntry()
# ─────────────────────────────────────────────────────────────

  async function cancelSupplierEntry(entry) {
    if (entry.notes?.includes('[REVERSED]')) { toast.error('Already reversed'); return }
    if (!window.confirm(`Reverse this ${entry.entry_type} of ${fmt(entry.amount)}?`)) return
    setSaving(true)
    try {
      const { error } = await supabase.rpc('reverse_supplier_entry', {
        p_entry_id:    entry.id,
        p_operator_id: user?.id || null,
      })
      if (error) throw error
      toast.success('Entry reversed')
      openSupplier(selected); load()
    } catch (e) { toast.error(e.message) }
    finally { setSaving(false) }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/pages/Other.jsx
# REPLACE: Purchasing.confirmReceive()
# Note: The cash counter log for the paid portion stays in JS
# (best-effort, non-financial). The stock, ledger, and PO status
# mutations are now atomic in the RPC.
# ─────────────────────────────────────────────────────────────

  async function confirmReceive() {
    const po = receiveModal

    if (po.status === 'received') {
      toast.error('This PO is already received')
      setReceiveModal(null)
      return
    }

    setReceiveModal(null)
    setReceiving(po.id)
    // Optimistic UI update
    setPOs(prev => prev.map(p =>
      p.id === po.id
        ? { ...p, status: 'received', received_date: new Date().toISOString().split('T')[0] }
        : p
    ))

    try {
      // Build items array for the RPC
      const items = po.purchase_order_items.map(item => {
        const prod = allProducts.find(p => String(p.id) === String(item.product_id))
        const conv = prod?.unit_conversions?.find(u => u.sale_unit === item.sale_unit)
        const bpq  = conv?.base_unit_qty && parseFloat(conv.base_unit_qty) > 0
          ? parseFloat(conv.base_unit_qty) : 1
        return {
          product_id:    parseInt(item.product_id),
          qty_ordered:   parseFloat(item.qty_ordered),
          base_unit_qty: bpq,
          unit_cost:     parseFloat(item.unit_cost || 0),
        }
      })

      const paidNowNum = Math.min(parseFloat(paidNow) || 0, parseFloat(po.total_amount))

      const { data: result, error } = await supabase.rpc('receive_purchase_order', {
        p_data: {
          po_id:        po.id,
          pay_type:     payType,
          pay_method:   payType === 'owed' ? null : payMethod,
          paid_now:     payType === 'split' ? paidNowNum : null,
          reference:    payType === 'owed' ? null : refNum || null,
          operator_id:  user?.id || null,
          items,
        },
      })
      if (error) throw error

      // Cash counter log for the paid portion — best-effort.
      const paid = result.paid
      if (payMethod === 'cash' && paid > 0) {
        try {
          await logCashMovement({
            amount:        parseFloat(paid.toFixed(2)),
            direction:     'out',
            sourceType:    'purchase_receive_payment',
            sourceId:      po.id,
            userId:        user?.id || null,
            paymentMethod: 'cash',
            reference:     refNum || null,
            meta: {
              po_number:   po.po_number,
              supplier_id: po.supplier_id,
              paid,
              owed:        result.owed,
            },
          })
        } catch (_) { /* non-blocking */ }
      }

      toast.success(`PO ${po.po_number} received`)
      setReceiving(null); refreshPOs()
    } catch (e) {
      toast.error(e.message || 'Receive failed')
      refreshPOs()       // roll back optimistic update on error
      setReceiving(null)
    }
  }


# ─────────────────────────────────────────────────────────────
# FILE: src/store/authStore.js
# CHANGE: Switch localStorage → sessionStorage
# This limits session exposure to the current browser tab.
# The user will need to log in again after closing the tab,
# which is appropriate for a POS terminal.
# ─────────────────────────────────────────────────────────────

# In the persist() middleware options, add:
#   storage: typeof window !== 'undefined'
#     ? window.sessionStorage
#     : undefined,
#
# Full updated persist block:

  persist(
    (set) => ({
      user: null,
      login:  (user) => set({ user }),
      logout: ()     => set({ user: null }),
    }),
    {
      name:    'shopos-auth',
      storage: typeof window !== 'undefined' ? window.sessionStorage : undefined,
      partialize: (state) => ({ user: state.user }),
    }
  )
