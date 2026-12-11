import { NavLink } from "react-router-dom";

/**
 * Menu latéral de l'application.
 *
 * Chaque entrée est un lien de routage : la classe « active » est posée automatiquement par NavLink sur la page
 * courante, et c'est elle que App.css met en valeur (pastille blanche sur fond rouge).
 * Les pictogrammes sont des tracés SVG en ligne : ils héritent de la couleur du texte (currentColor) et n'ont donc
 * besoin d'aucune bibliothèque d'icônes ni d'aucun fichier image.
 */
export function Sidebar() {
  return (
    <nav className="nav" aria-label="Navigation principale">
      <NavLink to="/" end>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z" />
          <path d="M12 9v4M12 17h.01" />
        </svg>
        Anomalies
      </NavLink>

      <NavLink to="/validation">
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <circle cx="12" cy="12" r="9" />
          <path d="m8 12.5 3 3 5-6" />
        </svg>
        Validation
      </NavLink>

      <NavLink to="/cloturees">
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M9 11l3 3L22 4" />
          <path d="M21 12v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11" />
        </svg>
        Clôturées
      </NavLink>

      <NavLink to="/health">
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M3 12h4l3-8 4 16 3-8h4" />
        </svg>
        Santé des flux
      </NavLink>

      <NavLink to="/detection">
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M3 7V5a2 2 0 0 1 2-2h2M17 3h2a2 2 0 0 1 2 2v2M21 17v2a2 2 0 0 1-2 2h-2M7 21H5a2 2 0 0 1-2-2v-2" />
          <path d="M7 12h10" />
        </svg>
        Détection
      </NavLink>

      <NavLink to="/dashboards">
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <rect x="3" y="3" width="7" height="9" rx="1.5" />
          <rect x="14" y="3" width="7" height="5" rx="1.5" />
          <rect x="14" y="12" width="7" height="9" rx="1.5" />
          <rect x="3" y="16" width="7" height="5" rx="1.5" />
        </svg>
        Dashboards
      </NavLink>
    </nav>
  );
}
