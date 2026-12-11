-- ============================================================
-- 006_multiflux.sql : prepare la base a plusieurs flux (RF, FACTURE, OA, ...)
--
-- - v_file_attempts expose la colonne flow (ajoutee EN FIN de liste : les droits
--   du role Grafana sont conserves)
-- - anomalies recoit la colonne flow (valeur par defaut 'RF' : les anomalies
--   existantes restent valides)
-- - v_anomalies_active expose flow (en fin de liste)
-- - un index couvre les requetes (flow, mode, type, date)
--
-- Migration REJOUABLE et sans perte de donnees.
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE VIEW v_file_attempts AS
SELECT event_id,
       event_ts,
       run_id,
       mode,
       folder,
       file_name,
       file_size,
       attempt,
       status,
       attempt_duration_ms,
       total_duration_ms,
       remote_size,
       error_message,
       flow
FROM transfer_events
WHERE event_type = 'file_attempt';

ALTER TABLE anomalies ADD COLUMN IF NOT EXISTS flow text NOT NULL DEFAULT 'RF';
CREATE INDEX IF NOT EXISTS idx_anomalies_flow ON anomalies (mode, flow, detected_at DESC);

CREATE OR REPLACE VIEW v_anomalies_active AS
SELECT
    a.id            AS anomaly_id,
    a.detected_at,
    a.anomaly_type,
    a.rule_name,
    a.score,
    a.severity,
    a.description,
    a.details,
    e.event_id,
    e.event_ts,
    e.event_type,
    a.run_id,
    e.file_name,
    e.attempt,
    e.status        AS event_status,
    a.mode,
    a.flow
FROM anomalies a
LEFT JOIN transfer_events e ON e.event_id = a.event_id
WHERE a.resolved = FALSE;

CREATE INDEX IF NOT EXISTS idx_events_flow_mode ON transfer_events (flow, mode, event_type, event_ts);

COMMIT;
