// src/components/ProtectedRoute.jsx
// Wraps any route to enforce authentication and role-based access.
// If user is not logged in → redirect to /login
// If user lacks permission  → redirect to their default landing page
import { Navigate, useLocation } from 'react-router-dom'
import { useAuth, defaultPageForRole } from '../store/authStore'

export default function ProtectedRoute({ children, roles }) {
  const { user } = useAuth()
  const { pathname } = useLocation()

  // Not logged in at all
  if (!user) {
    return <Navigate to="/login" replace state={{ from: pathname }} />
  }

  // Logged in but role not permitted for this route
  if (roles && !roles.includes(user.role)) {
    return <Navigate to={defaultPageForRole(user.role)} replace />
  }

  return children
}
