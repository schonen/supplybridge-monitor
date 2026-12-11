import type { ReactNode } from "react";

/** Indicateur de chargement : cercle qui tourne (l'animation « spin » est définie dans index.css). */
export function Spinner({ size = 16 }: { size?: number }) {
  return (
    <svg
      className="spinner"
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="3"
      strokeLinecap="round"
      aria-hidden="true"
    >
      <path d="M21 12a9 9 0 1 1-6.219-8.56" />
    </svg>
  );
}

/** Message affiché à la place d'un tableau vide : pictogramme, titre, explication. */
export function EmptyState({ title, children }: { title: string; children?: ReactNode }) {
  return (
    <div className="empty-state">
      <svg viewBox="0 0 24 24" aria-hidden="true">
        <circle cx="12" cy="12" r="9" />
        <path d="m8 12.5 3 3 5-6" />
      </svg>
      <strong>{title}</strong>
      {children && <span>{children}</span>}
    </div>
  );
}

/** Bandeau d'erreur (rôle « alert » : annoncé par les lecteurs d'écran). */
export function ErrorNotice({ message }: { message: string | null }) {
  if (!message) return null;
  return (
    <div className="error" role="alert">
      {message}
    </div>
  );
}
