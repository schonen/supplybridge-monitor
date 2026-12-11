import { Navigate, Outlet } from "react-router-dom";
import { useAuth } from "../hooks/useAuth";
import { Spinner } from "./StateViews";

/** Laisse passer les utilisateurs connectés ; sinon renvoie vers /login. */
export default function ProtectedRoute() {
  const { user, checking } = useAuth();
  if (checking) {
    return (
      <div className="empty-state" role="status">
        <Spinner size={22} />
        Vérification de la session…
      </div>
    );
  }
  return user ? <Outlet /> : <Navigate to="/login" replace />;
}
