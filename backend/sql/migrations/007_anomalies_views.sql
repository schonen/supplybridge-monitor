-- ============================================================
-- 007_anomalies_views.sql : phase 4.4 - preparation de la table anomalies pour l'API (4.5) et les tableaux de bord (4.6)
--
-- - ml_runs : une ligne par execution du detecteur (tracabilite : quand, quel flux, combien d'anomalies, parametres)
-- - anomalies.resolution_note : commentaire libre quand un humain cloture une anomalie
-- - v_anomalies        : TOUTES les anomalies (ouvertes et resolues), colonnes pretes pour Grafana / l'API
-- - v_anomalies_daily  : comptage par jour local, flux, gravite
-- - v_flow_health      : une ligne par (mode, flux) : dernier run, retard, runs en echec sur 7 jours, anomalies ouvertes
--
-- Migration REJOUABLE, sans perte de donnees. Les vues utilisent le fuseau Africa/Douala (modifier ici si besoin).
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE TABLE IF NOT EXISTS ml_runs (
    id           BIGSERIAL PRIMARY KEY,
    started_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    mode         TEXT NOT NULL,
    flow         TEXT NOT NULL,
    n_events     INTEGER,
    n_rules      INTEGER,
    n_zscore     INTEGER,
    n_ml         INTEGER,
    n_inserted   INTEGER,
    duration_ms  INTEGER,
    params       JSONB
);
CREATE INDEX IF NOT EXISTS idx_ml_runs_started ON ml_runs (started_at DESC);
CREATE INDEX IF NOT EXISTS idx_ml_runs_flow ON ml_runs (mode, flow, started_at DESC);

ALTER TABLE anomalies ADD COLUMN IF NOT EXISTS resolution_note TEXT;

-- Cloture coherente : une anomalie resolue porte une date.
ALTER TABLE anomalies DROP CONSTRAINT IF EXISTS anomalies_resolved_has_date;
ALTER TABLE anomalies ADD CONSTRAINT anomalies_resolved_has_date
    CHECK (resolved = FALSE OR resolved_at IS NOT NULL) NOT VALID;

CREATE OR REPLACE VIEW v_anomalies AS
SELECT
    a.id                                   AS anomaly_id,
    a.mode,
    a.flow,
    a.anomaly_type,
    a.rule_name,
    a.severity,
    CASE a.severity WHEN 'critical' THEN 4 WHEN 'high' THEN 3 WHEN 'medium' THEN 2 ELSE 1 END AS severity_rank,
    a.score,
    a.description,
    a.detected_at,
    COALESCE(e.event_ts, a.detected_at)    AS event_ts,
    (COALESCE(e.event_ts, a.detected_at) AT TIME ZONE 'Africa/Douala') AS event_local_ts,
    a.run_id,
    a.event_id,
    e.file_name,
    a.resolved,
    a.resolved_at,
    a.resolved_by,
    a.resolution_note,
    a.details
FROM anomalies a
LEFT JOIN transfer_events e ON e.event_id = a.event_id;

CREATE OR REPLACE VIEW v_anomalies_daily AS
SELECT
    (COALESCE(e.event_ts, a.detected_at) AT TIME ZONE 'Africa/Douala')::date AS day_local,
    a.mode, a.flow, a.anomaly_type, a.rule_name, a.severity,
    COUNT(*)                                        AS n,
    COUNT(*) FILTER (WHERE a.resolved = FALSE)      AS n_open
FROM anomalies a
LEFT JOIN transfer_events e ON e.event_id = a.event_id
GROUP BY 1, 2, 3, 4, 5, 6;

CREATE OR REPLACE VIEW v_flow_health AS
SELECT
    e.mode,
    e.flow,
    MAX(e.event_ts)                                                    AS last_event_ts,
    MAX(e.event_ts) FILTER (WHERE e.event_type = 'run_end')            AS last_run_end_ts,
    ROUND(EXTRACT(EPOCH FROM (now() - MAX(e.event_ts) FILTER (WHERE e.event_type = 'run_end'))) / 3600.0, 1)
                                                                       AS hours_since_last_run,
    COUNT(*) FILTER (WHERE e.event_type = 'run_end' AND e.event_ts >= now() - interval '7 days')            AS runs_7d,
    COUNT(*) FILTER (WHERE e.event_type = 'run_end' AND e.event_ts >= now() - interval '7 days'
                       AND COALESCE(e.status, 'ok') <> 'ok')                                               AS runs_not_ok_7d,
    COALESCE(MAX(o.n_open), 0)                                         AS anomalies_open,
    COALESCE(MAX(o.n_open_high), 0)                                    AS anomalies_open_high
FROM transfer_events e
LEFT JOIN (
    SELECT mode, flow,
           COUNT(*)                                                   AS n_open,
           COUNT(*) FILTER (WHERE severity IN ('high', 'critical'))   AS n_open_high
    FROM anomalies WHERE resolved = FALSE GROUP BY mode, flow
) o ON o.mode = e.mode AND o.flow = e.flow
GROUP BY e.mode, e.flow;

COMMIT;

-- ------------------------------------------------------------
-- DROITS (a adapter) : donner la lecture seule au role de Grafana / de l'API.
-- Trouver le nom du role :  \du      puis, par exemple :
--   GRANT SELECT ON v_anomalies, v_anomalies_daily, v_flow_health TO nom_du_role;
-- ------------------------------------------------------------
