import { BrowserRouter, Routes, Route, Navigate } from 'react-router-dom'
import { Toaster } from 'react-hot-toast'
import Sidebar from './components/Sidebar'
import ProtectedRoute from './components/ProtectedRoute'
import Dashboard from './pages/Dashboard'
import Billing from './pages/Billing'
import Bills from './pages/Bills'
import Login from './pages/Login'
import Inventory from './pages/Inventory'
import Purchasing from './pages/Purchasing'
import Customers from './pages/Customers'
import Credit from './pages/Credit'
import Reports from './pages/Reports'
import Suppliers from './pages/Suppliers'
import ActivityLog from './pages/ActivityLog'
import ReturnsHistory from './pages/ReturnsHistory'
import Quotations from './pages/Quotations'
import CashCounter from './pages/CashCounter'
import Users from './pages/Users'
import { BillingProvider } from './context/BillingContext'
import { useAuth } from './store/authStore'

function Layout({ children }) {
  return (
    <div style={{ display: 'flex', height: '100vh', overflow: 'hidden' }}>
      <Sidebar />
      <main style={{ flex: 1, overflowY: 'auto', overflowX: 'hidden', background: 'var(--bg)' }}>
        {children}
      </main>
    </div>
  )
}

// Shorthand wrappers
const A   = ['admin']
const AC  = ['admin', 'cashier']
const AS  = ['admin', 'stock_manager']
const ASC = ['admin', 'stock_manager', 'cashier']

export default function App() {
  const { user } = useAuth()

  return (
    <BrowserRouter>
      <BillingProvider>
        <Routes>
          {/* Public route */}
          <Route path="/login" element={
            user ? <Navigate to="/" replace /> : <Login />
          } />

          {/* Billing — special full-height layout */}
          <Route path="/billing" element={
            <ProtectedRoute roles={AC}>
              <div style={{ display: 'flex', height: '100vh', overflow: 'hidden' }}>
                <Sidebar />
                <div style={{ flex: 1, overflow: 'hidden' }}><Billing /></div>
              </div>
            </ProtectedRoute>
          } />

          {/* Standard layout routes */}
          <Route path="/" element={
            <ProtectedRoute roles={A}>
              <Layout><Dashboard /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/bills" element={
            <ProtectedRoute roles={AC}>
              <Layout><Bills /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/quotations" element={
            <ProtectedRoute roles={AC}>
              <Layout><Quotations /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/inventory" element={
            <ProtectedRoute roles={ASC}>
              <Layout><Inventory /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/stock" element={
            <ProtectedRoute roles={ASC}>
              <Layout><Inventory initialTab="stock" /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/products" element={
            <ProtectedRoute roles={ASC}>
              <Layout><Inventory initialTab="products" /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/purchasing" element={
            <ProtectedRoute roles={AS}>
              <Layout><Purchasing /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/suppliers" element={
            <ProtectedRoute roles={AS}>
              <Layout><Suppliers /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/customers" element={
            <ProtectedRoute roles={AC}>
              <Layout><Customers /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/credit" element={
            <ProtectedRoute roles={AC}>
              <Layout><Credit /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/reports" element={
            <ProtectedRoute roles={A}>
              <Layout><Reports /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/cash-counter" element={
            <ProtectedRoute roles={AC}>
              <Layout><CashCounter /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/returns" element={
            <ProtectedRoute roles={AC}>
              <Layout><ReturnsHistory /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/activity" element={
            <ProtectedRoute roles={A}>
              <Layout><ActivityLog /></Layout>
            </ProtectedRoute>
          } />
          <Route path="/users" element={
            <ProtectedRoute roles={A}>
              <Layout><Users /></Layout>
            </ProtectedRoute>
          } />

          {/* Catch-all → login */}
          <Route path="*" element={<Navigate to="/login" replace />} />
        </Routes>

        <Toaster position="bottom-right" toastOptions={{
          style: { background: 'var(--ink)', color: '#fff', borderRadius: 12, fontSize: 14, fontFamily: 'var(--font)', fontWeight: 700, padding: '12px 18px' },
          success: { iconTheme: { primary: 'var(--green)', secondary: '#fff' } },
          error:   { iconTheme: { primary: 'var(--red)',   secondary: '#fff' } },
        }} />
      </BillingProvider>
    </BrowserRouter>
  )
}
