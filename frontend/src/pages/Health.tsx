import { EmptyState, ErrorNotice } from "../components/StateViews";
import { useAsync } from "../hooks/useAsync";
import { fetchFlows } from "../services/api";
import type { FlowHealth } from "../types";

type State = "is-ok" | "is-warn" | "is-alert";

const STATE_LABELS: Record<State, string> = {
  "is-alert": "À traiter",
  "is-warn": "À surveiller",
  "is-ok": "Nominal",
};

/** Niveau d'un flux : alerte s'il a des anomalies graves ouvertes, surveillance s'il a des anomalies ou des échecs récents. */
function stateOf(flow: FlowHealth): State {
  if ((flow.anomalies_open_high ?? 0) > 0) return "is-alert";
  if ((flow.anomalies_open ?? 0) > 0 || (flow.runs_not_ok_7d ?? 0) > 0) return "is-warn";
  return "is-ok";
}

/**
 * Santé des flux : une carte par flux (anomalies ouvertes, graves, échecs sur 7 jours, retard du dernier run).
 * Les données sont rechargées à l'ouverture de la page et à chaque clic sur « Actualiser ».
 */
export default function HealthPage() {
  const flows = useAsync(fetchFlows, "flows");
  const rows = flows.data ?? [];

  const totalOpen = rows.reduce((sum, r) => sum + (r.anomalies_open ?? 0), 0);
  const totalHigh = rows.reduce((sum, r) => sum + (r.anomalies_open_high ?? 0), 0);
  const toHandle = rows.filter((r) => stateOf(r) === "is-alert").length;

  return (
    <>
      <div className="card">
        <h2>Santé des flux</h2>
        <p className="lead">
          État de chaque transfert : anomalies en cours, exécutions en échec sur 7 jours et ancienneté du dernier
          passage.
        </p>
        <div className="filters">
          <button type="button" onClick={flows.reload} disabled={flows.loading}>
            {flows.loading ? "Chargement…" : "Actualiser"}
          </button>
        </div>
      </div>

      <ErrorNotice message={flows.error} />

      {rows.length > 0 && (
        <div className="health-summary">
          <div>
            <strong>{rows.length}</strong>
            <span>flux suivis</span>
          </div>
          <div>
            <strong>{totalOpen}</strong>
            <span>anomalies ouvertes</span>
          </div>
          <div>
            <strong>{totalHigh}</strong>
            <span>graves</span>
          </div>
          <div>
            <strong>{toHandle}</strong>
            <span>flux à traiter</span>
          </div>
        </div>
      )}

      {rows.length === 0 && !flows.loading && !flows.error && (
        <div className="card">
          <EmptyState title="Aucun flux suivi">Aucun événement n'a encore été reçu.</EmptyState>
        </div>
      )}

      <div className="grid-health">
        {rows.map((r) => {
          const high = r.anomalies_open_high ?? 0;
          const runs = r.runs_7d ?? 0;
          const fails = r.runs_not_ok_7d ?? 0;
          const state = stateOf(r);
          const failPct = runs > 0 ? Math.min(100, (fails / runs) * 100) : 0;
          return (
            <div className={`health-item ${state}`} key={r.flow}>
              <div className="kpi-head">
                <h3>{r.flow}</h3>
                <span className="kpi-state">{STATE_LABELS[state]}</span>
              </div>

              <div className="kpi-main">
                <div>
                  <div className="kpi-value">{r.anomalies_open ?? "—"}</div>
                  <div className="kpi-label">Anomalies ouvertes</div>
                </div>
                <div>
                  <div className={`kpi-value${high > 0 ? " is-red" : ""}`}>{r.anomalies_open_high ?? "—"}</div>
                  <div className="kpi-label">Graves</div>
                </div>
              </div>

              <div className="kpi-label">
                Échecs sur 7 jours : <strong>{fails}</strong> sur <strong>{runs}</strong> exécutions
              </div>
              <div className="kpi-bar" role="img" aria-label={`${failPct.toFixed(0)} % d'exécutions en échec`}>
                <span style={{ width: `${failPct}%` }} />
              </div>

              <div className="kpi-foot">
                <span>Retard depuis le dernier run</span>
                <strong>
                  {r.hours_since_last_run != null ? `${Number(r.hours_since_last_run).toFixed(1)} h` : "—"}
                </strong>
              </div>
            </div>
          );
        })}
      </div>
    </>
  );
}
