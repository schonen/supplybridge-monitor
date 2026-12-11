import { useState } from "react";

// ---------------------------------------------------------------------------
// GRAFANA
// ---------------------------------------------------------------------------

/**
 * Adresse publique de Grafana : celle de l'interface elle-même, car nginx publie Grafana sous /grafana.
 * En local on obtient http://localhost:8080, en production l'adresse du serveur, sans rien à reconfigurer.
 */
const grafanaOrigin = window.location.origin;

const grafanaDashboards = [
  {
    id: "ssis-historique",
    nom: "Exports SSIS — Analyse historique",
    url: `${grafanaOrigin}/grafana/d/ssis-historique/exports-ssis-analyse-historique?orgId=1&from=now-90d&to=now&timezone=Africa%2FDouala&var-granularite=day&var-statut=$__all&var-etat=$__all&var-recherche_fichier=&var-type_csv=$__all`,
  },
  {
    id: "ssis-operationnel",
    nom: "Exports SSIS — Supervision opérationnelle",
    url: `${grafanaOrigin}/grafana/d/ssis-operationnel/exports-ssis-supervision-operationnelle?orgId=1&from=now-7d&to=now&timezone=Africa%2FDouala&var-type_csv=$__all&refresh=1m`,
  },
  {
    id: "factures-historique",
    nom: "Factures — Analyse historique",
    url: `${grafanaOrigin}/grafana/d/factures-historique/factures-analyse-historique?orgId=1&from=now-90d&to=now&timezone=Africa%2FDouala&var-granularite=day&var-statut=$__all&var-etat=$__all&var-recherche_fichier=`,
  },
  {
    id: "factures-operationnel",
    nom: "Factures — Supervision opérationnelle",
    url: `${grafanaOrigin}/grafana/d/factures-operationnel/factures-supervision-operationnelle?orgId=1&from=now-7d&to=now&timezone=Africa%2FDouala&refresh=1m`,
  },
  {
    id: "oa-historique",
    nom: "OA — Analyse historique",
    url: `${grafanaOrigin}/grafana/d/oa-historique/oa-analyse-historique?orgId=1&from=now-90d&to=now&timezone=Africa%2FDouala&var-granularite=day&var-statut=$__all&var-etat=$__all&var-recherche_fichier=`,
  },
  {
    id: "oa-operationnel",
    nom: "OA — Supervision opérationnelle",
    url: `${grafanaOrigin}/grafana/d/oa-operationnel/oa-supervision-operationnelle?orgId=1&from=now-7d&to=now&timezone=Africa%2FDouala&refresh=1m`,
  },
  {
    id: "rf-historique",
    nom: "RF — Analyse historique",
    url: `${grafanaOrigin}/grafana/d/rf-historique/rf-analyse-historique?orgId=1&from=now-90d&to=now&timezone=Africa%2FDouala&var-granularite=day&var-statut=$__all&var-etat=$__all&var-recherche_fichier=`,
  },
  {
    id: "rf-operationnel",
    nom: "RF — Supervision opérationnelle",
    url: `${grafanaOrigin}/grafana/d/rf-operationnel/rf-supervision-operationnelle?orgId=1&from=now-7d&to=now&timezone=Africa%2FDouala&refresh=1m`,
  },
];

const Dashboards = () => {
  const [selectedDash, setSelectedDash] = useState(grafanaDashboards[0].id);
  const [expanded, setExpanded] = useState(false);
  const [manualReload, setManualReload] = useState(0);

  const currentGrafana = grafanaDashboards.find((d) => d.id === selectedDash) ?? grafanaDashboards[0];

  const frameClass = expanded ? "dash-frame dash-frame--expanded" : "dash-frame";

  return (
    <div className={`dash${expanded ? " dash--expanded" : ""}`}>
      <div className="dash-head">
        <h2>Tableaux de bord</h2>

        <div
          className="chips chips-pages"
          role="group"
          aria-label="Choisir un tableau de bord"
        >
          {grafanaDashboards.map((d) => (
            <button
              key={d.id}
              type="button"
              className="chip"
              aria-pressed={selectedDash === d.id}
              onClick={() => setSelectedDash(d.id)}
            >
              {d.nom}
            </button>
          ))}
        </div>
      </div>

      <div className={frameClass}>
        <div className="dash-toolbar">
          <strong>{currentGrafana.nom}</strong>

          <div className="dash-toolbar-actions">
            <a
              href={currentGrafana.url}
              target="_blank"
              rel="noopener noreferrer"
            >
              Ouvrir dans Grafana
            </a>

            <button
              type="button"
              className="dash-expand"
              onClick={() => setExpanded((v) => !v)}
              title={expanded ? "Réduire" : "Agrandir en plein écran"}
              aria-label={expanded ? "Réduire" : "Agrandir en plein écran"}
            >
              {expanded ? (
                <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">
                  <path
                    d="M9 9H5V5M15 9h4V5M9 15H5v4M15 15h4v4"
                    fill="none"
                    stroke="currentColor"
                    strokeWidth="2"
                    strokeLinecap="round"
                  />
                </svg>
              ) : (
                <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">
                  <path
                    d="M9 5H5v4M15 5h4v4M9 19H5v-4M15 19h4v-4"
                    fill="none"
                    stroke="currentColor"
                    strokeWidth="2"
                    strokeLinecap="round"
                  />
                </svg>
              )}
            </button>
          </div>
        </div>

        <div className="live-bar">
          <span className="spacer">
            <button
              type="button"
              className="secondary"
              onClick={() => setManualReload((n) => n + 1)}
            >
              Recharger
            </button>
          </span>
        </div>

        <iframe
          key={`g-${selectedDash}-${manualReload}`}
          src={currentGrafana.url}
          width="100%"
          height="100%"
          frameBorder="0"
          title="Grafana Dashboard"
          allowFullScreen
        />
      </div>
    </div>
  );
};

export default Dashboards;