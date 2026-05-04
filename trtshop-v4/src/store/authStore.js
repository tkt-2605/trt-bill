// src/store/authStore.js
// Session-persisted auth store using Zustand + sessionStorage.
// Staff sign in via verify_user_credentials RPC (bcrypt, no Supabase Auth dependency).
// User object: { id, username, full_name, role }
import { create } from 'zustand'
import { persist, createJSONStorage } from 'zustand/middleware'

export const useAuthStore = create(
  persist(
    (set) => ({
      user: null,
      registerName: null,
      login:  (user, registerName = 'Main Register') => set({ user, registerName }),
      setRegister: (registerName) => set({ registerName }),
      logout: ()     => set({ user: null, registerName: null }),
    }),
    {
      name: 'shopos-auth',
      storage: createJSONStorage(() => sessionStorage),
      partialize: (state) => ({ user: state.user, registerName: state.registerName }),
    }
  )
)

export function useAuth() {
  return useAuthStore()
}

export const ROLES = {
  ADMIN:         'admin',
  CASHIER:       'cashier',
  STOCK_MANAGER: 'stock_manager',
}

const ROLE_DEFAULTS = {
  admin:         '/',
  cashier:       '/billing',
  stock_manager: '/inventory',
}

export function defaultPageForRole(role) {
  return ROLE_DEFAULTS[role] || '/billing'
}

export const ROUTE_PERMISSIONS = {
  '/billing':    ['admin', 'cashier'],
  '/bills':      ['admin', 'cashier'],
  '/':           ['admin'],
  '/inventory':  ['admin', 'cashier', 'stock_manager'],
  '/stock':      ['admin', 'cashier', 'stock_manager'],
  '/products':   ['admin', 'cashier', 'stock_manager'],
  '/purchasing': ['admin', 'stock_manager'],
  '/suppliers':  ['admin', 'stock_manager'],
  '/customers':  ['admin', 'cashier'],
  '/credit':     ['admin'],
  '/reports':    ['admin'],
  '/activity':   ['admin'],
  '/cash-counter': ['admin', 'cashier'],
  '/quotations': ['admin', 'cashier'],
  '/users':      ['admin'],
  '/login':      ['admin', 'cashier', 'stock_manager'],
}
