/** Mise en forme des dates, durées et nombres pour l'affichage. */

/** Date ISO -> « jj/mm/aaaa hh:mm:ss » (heure locale du navigateur). Valeur absente -> « — ». */
export function formatDateTime(value?: string | null): string {
  if (!value) return "—";
  const d = new Date(value);
  if (Number.isNaN(d.getTime())) return value;
  return d.toLocaleString("fr-FR", {
    day: "2-digit",
    month: "2-digit",
    year: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

/** Heure seule (« hh:mm:ss »), pour les indicateurs « actualisé à ». */
export function formatTime(date: Date | null): string {
  return date ? date.toLocaleTimeString("fr-FR") : "—";
}

/** Durée en millisecondes -> « 850 ms », « 2,5 s », « 3 min 12 s ». */
export function formatDuration(ms?: number | null): string {
  if (ms == null) return "—";
  if (ms < 1000) return `${Math.round(ms)} ms`;
  const seconds = ms / 1000;
  if (seconds < 60) return `${seconds.toLocaleString("fr-FR", { maximumFractionDigits: 1 })} s`;
  const minutes = Math.floor(seconds / 60);
  return `${minutes} min ${Math.round(seconds % 60)} s`;
}

/** Nombre avec séparateur de milliers français. */
export function formatNumber(value: number, digits = 0): string {
  return value.toLocaleString("fr-FR", { maximumFractionDigits: digits });
}

/** Texte coupé à `max` caractères avec des points de suspension. */
export function truncate(text: string | null | undefined, max = 140): string {
  const t = text ?? "";
  return t.length > max ? `${t.slice(0, max)}…` : t;
}
