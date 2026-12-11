import { useEffect, useState } from "react";
import { EmptyState, ErrorNotice, Spinner } from "../components/StateViews";
import { useAsync } from "../hooks/useAsync";
import { useAuth } from "../hooks/useAuth";
import { FLOWS } from "../lib/config";
import { formatDateTime, formatDuration } from "../lib/format";
import { fetchDetectionRuns, startDetection } from "../services/api";

const POLL_MS = 4_000;
const POLL_MAX = 20; // 20 × 4 s : on arrête d'attendre après 80 secondes

/**
 * Pilotage de la détection d'anomalies : lancement d'une analyse et historique des analyses passées.
 *
 * L'analyse s'exécute côté serveur, en arrière-plan ; la page interroge l'historique jusqu'à voir apparaître son résultat.
 *
 * Deux sélecteurs de flux distincts :
 *  - « Flux à analyser » (carte du haut) : ce que l'on demande au serveur d'analyser ;
 *  - « Flux » (carte de l'historique) : ce que l'on veut consulter. Le filtre est appliqué côté client.
 */
export default function DetectionPage() {
  const { isAdmin } = useAuth();

  // Lancement d'une analyse
  const [flow, setFlow] = useState("ALL");
  const [sending, setSending] = useState(false);
  const [waiting, setWaiting] = useState(false);
  const [baseline, setBaseline] = useState(0);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  // Filtre de l'historique ("" = tous les flux)
  const [historyFlow, setHistoryFlow] = useState("");

  // Historique complet des analyses ; le filtre par flux est appliqué ensuite côté client
  const history = useAsync(() => fetchDetectionRuns(), "history");
  const allRuns = history.data ?? [];

  // On filtre les analyses côté client (dans le navigateur) selon le flux sélectionné
  const runs = historyFlow ? allRuns.filter((r) => r.flow === historyFlow) : allRuns;

  // Sonde : la dernière analyse enregistrée, TOUS flux confondus. L'attente d'un résultat s'appuie sur elle et non
  // sur l'historique affiché : sinon, filtrer sur RF pendant qu'on analyse FACTURES ne ferait jamais « apparaître »
  // la fin de l'analyse.
  const probe = useAsync(() => fetchDetectionRuns(undefined, 1), "latest");
  const latestId = probe.data?.[0]?.id ?? 0;

  const { reload: reloadHistory } = history;
  const { reload: reloadProbe } = probe;

  // Analyse terminée = une ligne plus récente que celle connue au lancement est apparue
  const finished = waiting && latestId > baseline;
  const isWaiting = waiting && !finished;

  // Attente du résultat : on interroge la sonde à intervalle régulier, au plus POLL_MAX fois
  useEffect(() => {
    if (!isWaiting) return;
    let attempts = 0;
    const timer = window.setInterval(() => {
      attempts += 1;
      reloadProbe();
      if (attempts >= POLL_MAX) setWaiting(false);
    }, POLL_MS);
    return () => window.clearInterval(timer);
  }, [isWaiting, reloadProbe]);

  // Dès que l'analyse est terminée, on rafraîchit la liste affichée pour y montrer le résultat
  useEffect(() => {
    if (finished) reloadHistory();
  }, [finished, reloadHistory]);

  async function launch() {
    setSending(true);
    setError(null);
    setMessage(null);
    setBaseline(latestId);
    try {
      await startDetection(flow);
      setMessage("Analyse lancée sur le serveur. Les résultats s'afficheront ici dès qu'elle sera terminée.");
      setWaiting(true);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSending(false);
    }
  }

  const filtered = historyFlow !== "";

  return (
    <>
      <div className="card">
        <h2>Détection d'anomalies</h2>
        <p className="lead">
          Trois méthodes complémentaires examinent les transferts. Les anomalies nouvelles et critiques déclenchent une
          alerte par e-mail.
        </p>
        <div className="method-grid">
          <div className="method">
            <h3>Règles métier</h3>
            <p>Seuils fixes et explicables : nombre de tentatives, exécution incomplète, volume anormal.</p>
          </div>
          <div className="method">
            <h3>Statistique (z-score)</h3>
            <p>Compare chaque exécution au comportement habituel du flux : taux d'échec, durée.</p>
          </div>
          <div className="method">
            <h3>Apprentissage automatique</h3>
            <p>L'Isolation Forest repère les combinaisons de mesures rares, sans seuil écrit à la main.</p>
          </div>
        </div>

        <div className="filters">
          <label>
            Flux à analyser
            <select value={flow} onChange={(e) => setFlow(e.target.value)}>
              <option value="ALL">Tous les flux</option>
              {FLOWS.map((f) => (
                <option key={f} value={f}>
                  {f}
                </option>
              ))}
            </select>
          </label>
          <button type="button" onClick={launch} disabled={!isAdmin || sending || isWaiting}>
            {sending || isWaiting ? (
              <>
                <Spinner /> Analyse en cours…
              </>
            ) : (
              "Lancer l'analyse"
            )}
          </button>
        </div>
        {!isAdmin && <p className="muted">Le lancement d'une analyse est réservé aux administrateurs.</p>}
      </div>

      {(finished || message) && (
        <div className="success" role="status">
          {finished ? "Analyse terminée : le résultat figure en tête de l'historique." : message}
        </div>
      )}
      <ErrorNotice message={error ?? history.error ?? probe.error} />

      <div className="card table-wrap">
        <h2>
          Historique des analyses
          <span className="count" aria-label={`${runs.length} analyse(s)`}>
            {runs.length}
          </span>
        </h2>

        <div className="filters" style={{ marginBottom: "1rem" }}>
          <label>
            Flux
            <select value={historyFlow} onChange={(e) => setHistoryFlow(e.target.value)}>
              <option value="">(tous)</option>
              {FLOWS.map((f) => (
                <option key={f} value={f}>
                  {f}
                </option>
              ))}
            </select>
          </label>
          <button type="button" className="secondary" onClick={reloadHistory} disabled={history.loading}>
            {history.loading ? "Chargement…" : "Actualiser"}
          </button>
        </div>

        <table>
          <thead>
            <tr>
              <th>Date</th>
              <th>Flux</th>
              <th className="num">Événements</th>
              <th className="num">Règles</th>
              <th className="num">Z-score</th>
              <th className="num">Apprentissage</th>
              <th className="num">Nouvelles</th>
              <th className="num">Durée</th>
            </tr>
          </thead>
          <tbody>
            {runs.length === 0 && !history.loading && (
              <tr>
                <td colSpan={8}>
                  <EmptyState title="Aucune analyse enregistrée">
                    {filtered
                      ? `Aucune analyse n'a encore été enregistrée pour le flux ${historyFlow}.`
                      : "Lancez une première analyse, ou attendez la prochaine exécution automatique."}
                  </EmptyState>
                </td>
              </tr>
            )}
            {runs.map((r) => (
              <tr key={r.id}>
                <td>{formatDateTime(r.started_at)}</td>
                <td className="cell-flow">{r.flow}</td>
                <td className="num">{r.n_events ?? "—"}</td>
                <td className="num">{r.n_rules ?? "—"}</td>
                <td className="num">{r.n_zscore ?? "—"}</td>
                <td className="num">{r.n_ml ?? "—"}</td>
                <td className="num">
                  <strong>{r.n_inserted ?? "—"}</strong>
                </td>
                <td className="num">{formatDuration(r.duration_ms)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  );
}