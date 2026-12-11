import { Fragment, useMemo, useState } from "react";
import { AnomalyDetail } from "../components/AnomalyDetail";
import { ResolvedBadge, SeverityBadge } from "../components/StatusBadge";
import { EmptyState, ErrorNotice } from "../components/StateViews";
import { useAsync } from "../hooks/useAsync";
import { useAuth } from "../hooks/useAuth";
import { ruleLabel } from "../lib/anomalyLabels";
import { FLOWS } from "../lib/config";
import { formatDateTime, truncate } from "../lib/format";
import { fetchAnomalies, reopenAnomaly } from "../services/api";

/**
 * Historique des anomalies clôturées : qui les a traitées, quand, et avec quelle cause.
 * Un administrateur peut rouvrir une anomalie clôturée par erreur.
 */
export default function ClosedAnomaliesPage() {
  const { isAdmin } = useAuth();
  const [flow, setFlow] = useState("");
  const [operator, setOperator] = useState("");
  const [selectedId, setSelectedId] = useState<number | null>(null);
  const [busyId, setBusyId] = useState<number | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);

  const list = useAsync(
    () =>
      fetchAnomalies({
        flow: flow || undefined,
        resolved: true,
        sort: "detected_at",
        order: "desc",
        limit: 500,
      }),
    flow,
  );

  // Tri par date de clôture décroissante, puis filtre sur le nom de l'opérateur (côté navigateur)
  const items = useMemo(() => {
    const needle = operator.trim().toLowerCase();
    return [...(list.data?.items ?? [])]
      .filter((a) => !needle || (a.resolved_by ?? "").toLowerCase().includes(needle))
      .sort((a, b) => {
        const ta = new Date(a.resolved_at || a.detected_at || 0).getTime();
        const tb = new Date(b.resolved_at || b.detected_at || 0).getTime();
        return tb - ta;
      });
  }, [list.data, operator]);

  async function onReopen(id: number) {
    setBusyId(id);
    setActionError(null);
    try {
      await reopenAnomaly(id);
      setSelectedId(null);
      list.reload();
    } catch (e) {
      setActionError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusyId(null);
    }
  }

  return (
    <>
      <div className="card">
        <h2>
          Anomalies clôturées
          <span className="count" aria-label={`${items.length} anomalie(s)`}>
            {items.length}
          </span>
        </h2>
        <p className="lead">
          Historique des anomalies résolues : opérateur, cause ou action corrective, date et heure de clôture.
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
            Opérateur
            <input value={operator} onChange={(e) => setOperator(e.target.value)} placeholder="Rechercher un nom" />
          </label>
          <button type="button" onClick={list.reload} disabled={list.loading}>
            {list.loading ? "Chargement…" : "Actualiser"}
          </button>
        </div>
      </div>

      <ErrorNotice message={list.error ?? actionError} />

      <div className="card table-wrap">
        <table>
          <thead>
            <tr>
              <th>N°</th>
              <th>Flux</th>
              <th>Gravité</th>
              <th>Problème</th>
              <th>Opérateur</th>
              <th>Cause / action</th>
              <th>Clôturée le</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            {items.length === 0 && !list.loading && (
              <tr>
                <td colSpan={8}>
                  <EmptyState title="Aucune anomalie clôturée">Rien à afficher pour ces filtres.</EmptyState>
                </td>
              </tr>
            )}
            {items.map((a) => {
              const isOpen = selectedId === a.anomaly_id;
              return (
                <Fragment key={a.anomaly_id}>
                  <tr className={`row sev-${a.severity}${isOpen ? " is-open" : ""}`}>
                    <td>
                      <strong>#{a.anomaly_id}</strong>
                    </td>
                    <td className="cell-flow">{a.flow}</td>
                    <td>
                      <SeverityBadge severity={a.severity} />
                    </td>
                    <td>{ruleLabel(a.rule_name)}</td>
                    <td>{a.resolved_by || "—"}</td>
                    <td>{truncate(a.resolution_note, 70) || "—"}</td>
                    <td>{formatDateTime(a.resolved_at)}</td>
                    <td className="cell-action">
                      <button
                        type="button"
                        className="secondary toggle"
                        aria-expanded={isOpen}
                        aria-controls={`closed-detail-${a.anomaly_id}`}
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
                      <td colSpan={8}>
                        <AnomalyDetail
                          anomaly={a}
                          panelId={`closed-detail-${a.anomaly_id}`}
                          footer={
                            <>
                              <p>
                                <ResolvedBadge resolved /> Clôturée par {a.resolved_by || "—"}.
                              </p>
                              {isAdmin && (
                                <div className="buttons">
                                  <button
                                    type="button"
                                    className="secondary btn-reopen"
                                    disabled={busyId === a.anomaly_id}
                                    onClick={() => onReopen(a.anomaly_id)}
                                  >
                                    Rouvrir
                                  </button>
                                </div>
                              )}
                            </>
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
      </div>
    </>
  );
}
