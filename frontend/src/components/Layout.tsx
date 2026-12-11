import { Outlet, useNavigate } from "react-router-dom";
import { useAuth } from "../hooks/useAuth";
import { Sidebar } from "./Sidebar";

/**
 * Cadre commun des pages connectées : barre haute (marque + session), menu latéral, zone de contenu.
 * La grille .shell place le menu à gauche et le contenu à droite ; sur petit écran le menu passe en bandeau.
 */
export function Layout() {
  const { user, isAdmin, logout } = useAuth();
  const navigate = useNavigate();

  function onLogout() {
    logout();
    navigate("/login", { replace: true });
  }

  return (
    <div className="layout">
      <header className="header">
        <div className="brand">
          <img className="brand-logo" src="/logo-sabc.png" alt="Boissons du Cameroun" />
          <h1>SupplyBridge Monitor</h1>
        </div>

        <div className="session">
          <div className="session-user">
            <strong>{user}</strong>
            <span className={`session-role${isAdmin ? " is-admin" : ""}`}>
              {isAdmin ? "Administrateur" : "Lecture seule"}
            </span>
          </div>
          <button type="button" className="secondary" onClick={onLogout}>
            Déconnexion
          </button>
        </div>
      </header>

      <div className="shell">
        <Sidebar />
        <main className="main">
          <Outlet />
        </main>
      </div>
    </div>
  );
}