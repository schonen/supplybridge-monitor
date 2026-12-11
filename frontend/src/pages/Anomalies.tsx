import { Fragment, useState } from "react";
import { Link } from "react-router-dom";
import { AnomalyDetail } from "../components/AnomalyDetail";
import { ResolvedBadge, SeverityBadge } from "../components/StatusBadge";
import { EmptyState, ErrorNotice } from "../components/StateViews";
import { useAsync } from "../hooks/useAsync";
import { ruleLabel } from "../lib/anomalyLabels";
import { FLOWS } from "../lib/config";
import { formatDateTime } from "../lib/format";
import { severityLabel } from "../lib/severity";
import { fetchAnomalies, fetchSummary } from "../services/api";
import type { Severity } from "../types";

const SEVERITIES: Severity[] = ["critical", "high", "medium", "low"];
const PAGE_LIMIT = 500; // plafond imposé par l'API (max_page_size)

/**
 * Consultation des anomalies : filtres, compteurs de gravité, tableau, fiche détaillée déployable.
 * La clôture se fait dans la page Validation, la liste des clôturées dans la page Clôturées.
 */
export default function AnomaliesPage() {
  const [flow, setFlow] = useState("");
  const [severity, setSeverity] = useState("");
  const [onlyOpen, setOnlyOpen] = useState(true);
  const [selectedId, setSelectedId] = useState<number | null>(null);

  // La clé de la requête change avec les filtres : les données sont alors rechargées
  const list = useAsync(
    () =>
      fetchAnomalies({
        flow: flow || undefined,
        severity: severity || undefined,
        resolved: onlyOpen ? false : undefined,
        sort: "event_ts",
        order: "desc",
        limit: PAGE_LIMIT,
      }),
    `${flow}|${severity}|${onlyOpen}`,
  );
  const summary = useAsync(fetchSummary, "summary");

  const items = list.data?.items ?? [];
  const total = list.data?.total ?? 0;

  const openBySeverity = (sev: Severity) =>
    (summary.data ?? []).filter((s) => s.severity === sev).reduce((sum, s) => sum + s.n, 0);

  function reload() {
    list.reload();
    summary.reload();
  }

  return (
    <>
      <div className="card">
        <h2>
          Liste des anomalies
          <span className="count" aria-label={`${total} anomalie(s)`}>
            {total}
          </span>
        </h2>
        <p className="lead">
          Incidents repérés automatiquement sur les transferts. Ouvrez une ligne pour comprendre ce qui s'est passé,
          puis traitez-la dans la page Validation.
        </p>
        <div className="filters">
          <label>
            Flux
            <select
              value={flow}
              onChange={(e) => {
                setFlow(e.target.value);
                setSelectedId(null); // referme la fiche ouverte
              }}
            >
              <option value="">(tous)</option>
              {FLOWS.map((f) => (
                <option key={f} value={f}>
                  {f}
                </option>
              ))}
            </select>
          </label>
          <label>
            Gravité
            <select value={severity} onChange={(e) => setSeverity(e.target.value)}>
              <option value="">(toutes)</option>
              {SEVERITIES.map((s) => (
                <option key={s} value={s}>
                  {severityLabel(s)}
                </option>
              ))}
            </select>
          </label>
          <label className="check">
            <input type="checkbox" checked={onlyOpen} onChange={(e) => setOnlyOpen(e.target.checked)} />
            Ouvertes seulement
          </label>
          <button type="button" onClick={reload} disabled={list.loading}>
            {list.loading ? "Chargement…" : "Actualiser"}
          </button>
        </div>
      </div>

      <div className="severity-strip" aria-label="Anomalies ouvertes par gravité">
        {SEVERITIES.map((sev) => (
          <div key={sev} className={`severity-pill sev-${sev}`}>
            <strong>{openBySeverity(sev)}</strong>
            <span>{severityLabel(sev)}s ouvertes</span>
          </div>
        ))}
      </div>

      <ErrorNotice message={list.error ?? summary.error} />

      <div className="card table-wrap">
        <table>
          <thead>
            <tr>
              <th>Date de l'incident</th>
              <th>Flux</th>
              <th>Gravité</th>
              <th>Problème</th>
              <th>Score</th>
              <th>État</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            {items.length === 0 && !list.loading && (
              <tr>
                <td colSpan={7}>
                  <EmptyState title="Aucune anomalie">Aucun résultat pour ces filtres.</EmptyState>
                </td>
              </tr>
            )}
            {items.map((a) => {
              const isOpen = selectedId === a.anomaly_id;
              return (
                <Fragment key={a.anomaly_id}>
                  <tr className={`row sev-${a.severity}${isOpen ? " is-open" : ""}`}>
                    <td>{formatDateTime(a.event_local_ts || a.event_ts || a.detected_at)}</td>
                    <td className="cell-flow">{a.flow}</td>
                    <td>
                      <SeverityBadge severity={a.severity} />
                    </td>
                    <td>
                      {ruleLabel(a.rule_name)}
                      <span className="sub">{a.rule_name}</span>
                    </td>
                    <td>{a.score != null ? Number(a.score).toFixed(2) : "—"}</td>
                    <td>
                      <ResolvedBadge resolved={Boolean(a.resolved)} />
                    </td>
                    <td className="cell-action">
                      <button
                        type="button"
                        className="secondary toggle"
                        aria-expanded={isOpen}
                        aria-controls={`detail-${a.anomaly_id}`}
                        onClick={() => setSelectedId(isOpen ? null : a.anomaly_id)}
                      >
                        {isOpen ? "Masquer" : "Détail"}
                        <svg viewBox="0 0 24 24" aria-hidden="true">
                          <path d="m6 9 6 6 6-6" />
                        </svg>
                      </button>
                    </td>
                  </tr>
                  {isOpen && (
                    <tr className="detail-row">
                      <td colSpan={7}>
                        <AnomalyDetail
                          anomaly={a}
                          panelId={`detail-${a.anomaly_id}`}
                          footer={
                            a.resolved ? (
                              <p>Cette anomalie est clôturée.</p>
                            ) : (
                              <>
                                <p>
                                  Cette anomalie est ouverte : indiquez la cause et l'action menée pour la clôturer.
                                </p>
                                <div className="buttons">
                                  <Link className="btn dark" to="/validation">
                                    Clôturer dans Validation
                                  </Link>
                                </div>
                              </>
                            )
                          }
                        />
                      </td>
                    </tr>
                  )}
                </Fragment>
              );
            })}
          </tbody>
        </table>
        {total > items.length && (
          <div className="table-foot">
            <span>
              {items.length} affichées sur {total}
            </span>
            <span>Affinez les filtres pour voir les autres.</span>
          </div>
        )}
      </div>
    </>
  );
}
