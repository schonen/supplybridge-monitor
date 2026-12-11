-- ============================================================
-- 003_remote_name.sql : ajoute remote_name (nom exact du fichier côté serveur distant) et raw à transfer_events
-- ============================================================

BEGIN;

ALTER TABLE transfer_events
    ADD COLUMN IF NOT EXISTS remote_name TEXT;

ALTER TABLE transfer_events
    ADD COLUMN IF NOT EXISTS raw JSONB;

CREATE INDEX IF NOT EXISTS idx_transfer_events_remote_name
    ON transfer_events (remote_name)
    WHERE remote_name IS NOT NULL;

COMMIT;
