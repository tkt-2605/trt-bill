// ── Shared audit & cash‑movement helpers ───────────────────────
import { supabase } from './supabase'

export async function logActivity(userId, action, entityType, entityId, details = null, old_values = null, new_values = null) {
  try {
    if (!userId) return
    await supabase.from('activity_log').insert({
      user_id: userId,
      action,
      entity_type: entityType,
      entity_id: entityId,
      details,
      old_values,
      new_values
    })
  } catch (_) {
    // Do not block the primary flow if audit logging fails.
  }
}

export async function logCashMovement({ amount, direction, sourceType, sourceId = null, userId = null, paymentMethod = 'cash', reference = null, registerName = 'Main Register', meta = {} }) {
  try {
    await supabase.rpc('record_cash_movement', {
      p_amount: amount,
      p_direction: direction,
      p_source_type: sourceType,
      p_source_id: sourceId,
      p_user_id: userId,
      p_payment_method: paymentMethod,
      p_reference: reference,
      p_meta: meta,
      p_register_name: registerName,
    })
  } catch (_) {
    // Migration may not exist in some environments; keep flow non-blocking with audit fallback.
    try {
      await supabase.from('activity_log').insert({
        user_id: userId,
        action: direction === 'in' ? 'CASH_IN' : 'CASH_OUT',
        entity_type: 'cash_counter',
        entity_id: sourceId,
        details: {
          amount,
          direction,
          source_type: sourceType,
          payment_method: paymentMethod,
          register_name: registerName,
          reference,
          ...meta,
        },
      })
    } catch (_) {}
  }
}
