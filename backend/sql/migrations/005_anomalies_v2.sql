-- ============================================================
-- 005_anomalies_v2.sql : anomalies rattachees a un run et un mode, sans doublon
--
-- - ajoute run_id et mode (filtrage, jointures, dashboards)
-- - interdit d'enregistrer deux fois la meme anomalie (detection rejouable)
-- - ajoute des controles de valeurs (severite, type, mode)
-- - ajoute mode a la vue v_anomalies_active (en fin de liste : droits Grafana conserves)
--
-- Les anomalies sont des donnees DERIVEES (recalculables) : les eventuelles
-- lignes de l'ancien format (sans mode) sont supprimees.
-- Migration rejouable sans risque.
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;

ALTER TABLE anomalies ADD COLUMN IF NOT EXISTS run_id uuid;
ALTER TABLE anomalies ADD COLUMN IF NOT EXISTS mode   text;

DELETE FROM anomalies WHERE mode IS NULL OR run_id IS NULL;

ALTER TABLE anomalies ALTER COLUMN run_id    SET NOT NULL;
ALTER TABLE anomalies ALTER COLUMN mode      SET NOT NULL;
ALTER TABLE anomalies ALTER COLUMN rule_name SET NOT NULL;

ALTER TABLE anomalies DROP CONSTRAINT IF EXISTS anomalies_mode_check;
ALTER TABLE anomalies ADD CONSTRAINT anomalies_mode_check
    CHECK (mode IN ('Test', 'Production', 'Historique', 'Synthetique'));

ALTER TABLE anomalies DROP CONSTRAINT IF EXISTS anomalies_severity_check;
ALTER TABLE anomalies ADD CONSTRAINT anomalies_severity_check
    CHECK (severity IN ('low', 'medium', 'high', 'critical'));

ALTER TABLE anomalies DROP CONSTRAINT IF EXISTS anomalies_type_check;
ALTER TABLE anomalies ADD CONSTRAINT anomalies_type_check
    CHECK (anomaly_type IN ('regle', 'zscore', 'isolation_forest'));

-- Anti-doublon : une regle ne peut signaler qu'une fois le meme evenement,
-- ou (si aucun evenement n'est rattache) qu'une fois le meme run.
CREATE UNIQUE INDEX IF NOT EXISTS uq_anomalies_event
    ON anomalies (rule_name, event_id) WHERE event_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_anomalies_run
    ON anomalies (rule_name, run_id) WHERE event_id IS NULL;

CREATE INDEX IF NOT EXISTS idx_anomalies_run  ON anomalies (run_id);
CREATE INDEX IF NOT EXISTS idx_anomalies_mode ON anomalies (mode, detected_at DESC);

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
    a.mode
FROM anomalies a
LEFT JOIN transfer_events e ON e.event_id = a.event_id
WHERE a.resolved = FALSE;

COMMIT;
