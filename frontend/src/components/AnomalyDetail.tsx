import type { ReactNode } from "react";
import { analyse, detectorLabel, ruleLabel } from "../lib/anomalyLabels";
import { formatDateTime } from "../lib/format";
import type { Anomaly } from "../types";
import { ResolvedBadge, SeverityBadge } from "./StatusBadge";

interface Props {
  anomaly: Anomaly;
  /** Identifiant HTML du panneau (lié au bouton « Détail » par aria-controls). */
  panelId: string;
  /** Zone d'actions en bas de la fiche (lien vers la validation, bouton « Rouvrir »...). */
  footer?: ReactNode;
}

/**
 * Fiche d'une anomalie, destinée à un opérateur : ce qui s'est passé, comment c'est identifié, les chiffres
 * qui justifient l'alerte, et la clôture le cas échéant. Aucune donnée brute (JSON, lignes de journal) n'est affichée.
 */
export function AnomalyDetail({ anomaly: a, panelId, footer }: Props) {
  const { rows, measures } = analyse(a);

  return (
    <section className="detail-panel" id={panelId}>
      <header className="detail-head">
        <h3>
          Anomalie #{a.anomaly_id} — {a.flow}
        </h3>
        <ResolvedBadge resolved={Boolean(a.resolved)} />
      </header>

      <p className="detail-desc">{a.description || "Aucune description fournie."}</p>

      <div className="detail-section">
        <h4>Identification</h4>
        <dl className="detail">
          <div>
            <dt>Gravité</dt>
            <dd>
              <SeverityBadge severity={a.severity} />
            </dd>
          </div>
          <div>
            <dt>Problème détecté</dt>
            <dd>
              {ruleLabel(a.rule_name)}
              <span className="sub muted">{a.rule_name}</span>
            </dd>
          </div>
          <div>
            <dt>Détecté par</dt>
            <dd>{detectorLabel(a.anomaly_type)}</dd>
          </div>
          <div>
            <dt>Score</dt>
            <dd>{a.score != null ? Number(a.score).toFixed(3) : "—"}</dd>
          </div>
          <div>
            <dt>Mode / flux</dt>
            <dd>
              {a.mode} · {a.flow}
            </dd>
          </div>
          <div>
            <dt>Incident survenu le</dt>
            <dd>{formatDateTime(a.event_local_ts || a.event_ts)}</dd>
          </div>
          <div>
            <dt>Détecté le</dt>
            <dd>{formatDateTime(a.detected_at)}</dd>
          </div>
          {a.file_name && (
            <div>
              <dt>Fichier concerné</dt>
              <dd>{a.file_name}</dd>
            </div>
          )}
          <div>
            <dt>Exécution</dt>
            <dd title={a.run_id}>{a.run_id.slice(0, 8)}…</dd>
          </div>
        </dl>
      </div>

      {rows.length > 0 && (
        <div className="detail-section">
          <h4>Pourquoi cette alerte</h4>
          <table className="analysis">
            <tbody>
              {rows.map((r) => (
                <tr key={r.label}>
                  <th scope="row">{r.label}</th>
                  <td>{r.value}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}

      {measures.length > 0 && (
        <div className="detail-section">
          <h4>Mesures comparées</h4>
          <div className="measures">
            {measures.map((m) => (
              <div key={m.key} className={`measure${m.outlier ? " is-outlier" : ""}`}>
                <span>{m.label}</span>
                <strong>{m.value}</strong>
                {m.deviation && <em>{m.deviation}</em>}
              </div>
            ))}
          </div>
        </div>
      )}

      {a.resolved && (
        <div className="detail-section">
          <h4>Clôture</h4>
          <div className="resolution-box">
            <strong>{a.resolved_by || "—"}</strong>
            <span className="muted"> · {formatDateTime(a.resolved_at)}</span>
            <p>{a.resolution_note || "Aucune cause renseignée."}</p>
          </div>
        </div>
      )}

      {footer && <footer className="detail-actions">{footer}</footer>}
    </section>
  );
}
