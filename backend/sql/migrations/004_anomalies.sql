-- ============================================================
-- 004_anomalies.sql : table des anomalies détectées
-- ============================================================
CREATE TABLE IF NOT EXISTS anomalies (
    id              BIGSERIAL PRIMARY KEY,
    event_id        UUID REFERENCES transfer_events(event_id) ON DELETE CASCADE,
    detected_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    anomaly_type    VARCHAR(30) NOT NULL,
    rule_name       VARCHAR(100),
    score           NUMERIC(10, 4),
    severity        VARCHAR(20) NOT NULL,
    description     TEXT,
    details         JSONB,
    resolved        BOOLEAN NOT NULL DEFAULT FALSE,
    resolved_at     TIMESTAMPTZ,
    resolved_by     VARCHAR(100)
);

CREATE INDEX IF NOT EXISTS idx_anomalies_event_id   ON anomalies(event_id);
CREATE INDEX IF NOT EXISTS idx_anomalies_severity   ON anomalies(severity);
CREATE INDEX IF NOT EXISTS idx_anomalies_detected   ON anomalies(detected_at DESC);
CREATE INDEX IF NOT EXISTS idx_anomalies_resolved   ON anomalies(resolved) WHERE resolved = FALSE;
CREATE INDEX IF NOT EXISTS idx_anomalies_type       ON anomalies(anomaly_type);

-- Forcer la recréation de la vue (CREATE OR REPLACE refuse de changer les colonnes)
DROP VIEW IF EXISTS v_anomalies_active CASCADE;

CREATE OR REPLACE VIEW v_anomalies_active AS
SELECT
    a.id                AS anomaly_id,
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
    e.run_id,
    e.file_name,
    e.attempt,
    e.status            AS event_status
FROM anomalies a
LEFT JOIN transfer_events e ON e.event_id = a.event_id
WHERE a.resolved = FALSE
ORDER BY a.detected_at DESC;