import { severityLabel } from "../lib/severity";
import type { Severity } from "../types";

/** Pastille de gravité. La couleur dépend de la classe (critical, high, medium, low), définie dans index.css. */
export function SeverityBadge({ severity }: { severity: Severity | string }) {
  const s = (severity || "low").toLowerCase();
  return <span className={`badge ${s}`}>{severityLabel(s)}</span>;
}

/** Pastille d'état : « Clôturée » en noir avec coche, « Ouverte » en contour rouge avec point. */
export function ResolvedBadge({ resolved }: { resolved: boolean }) {
  return <span className={`badge ${resolved ? "ok" : "warn"}`}>{resolved ? "Clôturée" : "Ouverte"}</span>;
}
