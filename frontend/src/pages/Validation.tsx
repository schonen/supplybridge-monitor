import { type FormEvent, Fragment, useState } from "react";
import { AnomalyDetail } from "../components/AnomalyDetail";
import { SeverityBadge } from "../components/StatusBadge";
import { EmptyState, ErrorNotice } from "../components/StateViews";
import { useAsync } from "../hooks/useAsync";
import { useAuth } from "../hooks/useAuth";
import { ruleLabel } from "../lib/anomalyLabels";
import { FLOWS } from "../lib/config";
import { truncate } from "../lib/format";
import { fetchAnomalies, resolveAnomaly } from "../services/api";
import type { Anomaly } from "../types";

/** Ce qui est déplié sous une ligne : la fiche de l'anomalie, ou le formulaire de clôture. */
type Panel = { id: number; kind: "detail" | "close" } | null;

/**
 * File de validation : les anomalies encore ouvertes, à traiter une par une.
 * Clôturer exige le nom de l'opérateur et la cause / l'action corrective : c'est la trace d'audit du traitement.
 */
export default function ValidationPage() {
  const { isAdmin } = useAuth();
  const [flow, setFlow] = useState("");
  const [panel, setPanel] = useState<Panel>(null);

  const [resolvedBy, setResolvedBy] = useState("");
  const [note, setNote] = useState("");
  const [formError, setFormError] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<number | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [lastClosed, setLastClosed] = useState<number | null>(null);

  const list = useAsync(
    () =>
      fetchAnomalies({
        flow: flow || undefined,
        resolved: false,
        sort: "severity",
        order: "desc",
        limit: 100,
      }),
    flow,
  );
  const items = list.data?.items ?? [];
  const total = list.data?.total ?? 0;

  function openCloseForm(a: Anomaly) {
    setPanel({ id: a.anomaly_id, kind: "close" });
    setResolvedBy("");
    setNote("");
    setFormError(null);
  }

  function closePanel() {
    setPanel(null);
    setFormError(null);
  }

  async function onConfirm(e: FormEvent, a: Anomaly) {
    e.preventDefault();
    const by = resolvedBy.trim();
    const cause = note.trim();
    if (by.length < 2 || !cause) {
      setFormError("Le nom de l'opérateur et la cause / action corrective sont obligatoires.");
      return;
    }
    setBusyId(a.anomaly_id);
    setActionError(null);
    setFormError(null);
    try {
      await resolveAnomaly(a.anomaly_id, by, cause);
      setLastClosed(a.anomaly_id);
      closePanel();
      list.reload();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusyId(null);
    }
  }

  return (
    <>
      <div className="card">
        <h2>
          Validation / clôture
          <span className="count" aria-label={`${total} anomalie(s) à traiter`}>
            {total}
          </span>
        </h2>
        <p className="lead">Les anomalies ouvertes, les plus graves en premier.</p>
        <p className="notice">
          Pour clôturer une anomalie, indiquez obligatoirement le <strong>nom de l'opérateur</strong> et la{" "}
          <strong>cause / action corrective</strong>.{" "}
          {!isAdmin && "Votre compte est en lecture seule : la clôture est réservée aux administrateurs."}
        </p>
        <div className="filters">
          <label>
            Flux
            <select
              value={flow}
              onChange={(e) => {
                setFlow(e.target.value);
                setPanel(null); // referme la fiche ou le formulaire ouvert
                setFormError(null);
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
          <button type="button" onClick={list.reload} disabled={list.loading}>
            {list.loading ? "Chargement…" : "Actualiser"}
          </button>
        </div>
      </div>

      {lastClosed !== null && (
        <div className="success" role="status">
          L'anomalie #{lastClosed} a bien été clôturée. Elle est consultable dans la page Clôturées.
        </div>
      )}
      <ErrorNotice message={list.error ?? actionError} />

      <div className="card table-wrap">
        <table>
          <thead>
            <tr>
              <th>N°</th>
              <th>Flux</th>
              <th>Gravité</th>
              <th>Problème</th>
              <th>Description</th>
              <th>Actions</th>
            </tr>
          </thead>
          <tbody>
            {items.length === 0 && !list.loading && (
              <tr>
                <td colSpan={6}>
                  <EmptyState title="Tout est à jour">Aucune anomalie ouverte pour ces filtres.</EmptyState>
                </td>
              </tr>
            )}
            {items.map((a) => {
              const showDetail = panel?.id === a.anomaly_id && panel.kind === "detail";
              const showForm = panel?.id === a.anomaly_id && panel.kind === "close";
              const busy = busyId === a.anomaly_id;
              return (
                <Fragment key={a.anomaly_id}>
                  <tr className={`row sev-${a.severity}${showDetail || showForm ? " is-open" : ""}`}>
                    <td>
                      <strong>#{a.anomaly_id}</strong>
                    </td>
                    <td className="cell-flow">{a.flow}</td>
                    <td>
                      <SeverityBadge severity={a.severity} />
                    </td>
                    <td>{ruleLabel(a.rule_name)}</td>
                    <td style={{ maxWidth: 360 }}>{truncate(a.description, 160)}</td>
                    <td>
                      <div className="row-actions">
                        <button
                          type="button"
                          className="secondary toggle"
                          aria-expanded={showDetail}
                          aria-controls={`validation-detail-${a.anomaly_id}`}
                          onClick={() => setPanel(showDetail ? null : { id: a.anomaly_id, kind: "detail" })}
                        >
                          Fiche
                          <svg viewBox="0 0 24 24" aria-hidden="true">
                            <path d="m6 9 6 6 6-6" />
                          </svg>
                        </button>
                        {!showForm && (
                          <button
                            type="button"
                            className="btn-resolve"
                            disabled={busy || !isAdmin}
                            title={isAdmin ? undefined : "Réservé aux administrateurs"}
                            onClick={() => openCloseForm(a)}
                          >
                            Clôturer
                          </button>
                        )}
                      </div>
                    </td>
                  </tr>

                  {showDetail && (
                    <tr className="detail-row">
                      <td colSpan={6}>
                        <AnomalyDetail anomaly={a} panelId={`validation-detail-${a.anomaly_id}`} />
                      </td>
                    </tr>
                  )}

                  {showForm && (
                    <tr className="detail-row">
                      <td colSpan={6}>
                        <form className="detail-panel" onSubmit={(e) => onConfirm(e, a)}>
                          <header className="detail-head">
                            <h3>
                              Clôturer l'anomalie #{a.anomaly_id} — {a.flow}
                            </h3>
                            <SeverityBadge severity={a.severity} />
                          </header>
                          <p className="detail-desc">{a.description}</p>
                          <div className="detail-section">
                            <div className="filters">
                              <label>
                                Nom de l'opérateur *
                                <input
                                  value={resolvedBy}
                                  onChange={(e) => setResolvedBy(e.target.value)}
                                  placeholder="Ex. Jean Dupont"
                                  maxLength={100}
                                  required
                                  autoFocus
                                />
                              </label>
                              <label style={{ minWidth: 280, flex: 1 }}>
                                Cause / action corrective *
                                <input
                                  value={note}
                                  onChange={(e) => setNote(e.target.value)}
                                  placeholder="Cause identifiée et action menée"
                                  maxLength={2000}
                                  required
                                />
                              </label>
                            </div>
                            {formError && (
                              <div className="error" role="alert" style={{ marginTop: "0.8rem" }}>
                                {formError}
                              </div>
                            )}
                          </div>
                          <footer className="detail-actions">
                            <p>Cette action est enregistrée avec votre nom et l'heure de clôture.</p>
                            <div className="buttons">
                              <button type="button" className="secondary" disabled={busy} onClick={closePanel}>
                                Annuler
                              </button>
                              <button
                                type="submit"
                                className="btn-resolve"
                                disabled={busy || !resolvedBy.trim() || !note.trim()}
                              >
                                {busy ? "Clôture…" : "Confirmer la clôture"}
                              </button>
                            </div>
                          </footer>
                        </form>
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
            <span>Les plus graves sont listées en premier.</span>
          </div>
        )}
      </div>
    </>
  );
}
