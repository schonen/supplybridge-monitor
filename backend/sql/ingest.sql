-- ============================================================
-- ingest.sql : transforme les lignes brutes de staging_events_raw
-- en lignes de transfer_events. IDEMPOTENT : rejouable sans doublon.
--
-- Prérequis (assuré par Ingest-Events.ps1) : staging_events_raw vient d'être
-- remplie par \copy avec le contenu du fichier events.jsonl.
-- Tout se passe dans UNE transaction : tout ou rien.
-- ============================================================
BEGIN;

-- 1) Lignes lues, et lignes qui ne sont pas du JSON valide
CREATE TEMP TABLE ingest_stats ON COMMIT DROP AS
SELECT
    count(*)                                                    AS lignes_lues,
    count(*) FILTER (WHERE NOT pg_input_is_valid(line, 'jsonb')) AS json_invalides
FROM staging_events_raw
WHERE line IS NOT NULL AND btrim(line) <> '';

-- 2) Les lignes JSON valides, converties en jsonb
CREATE TEMP TABLE parsed ON COMMIT DROP AS
SELECT line::jsonb AS j
FROM staging_events_raw
WHERE line IS NOT NULL AND btrim(line) <> ''
  AND pg_input_is_valid(line, 'jsonb');

-- 3) Celles qui respectent le contrat d'événements
CREATE TEMP TABLE valid ON COMMIT DROP AS
SELECT j
FROM parsed
WHERE jsonb_typeof(j) = 'object'
  AND pg_input_is_valid(j->>'event_id',  'uuid')
  AND pg_input_is_valid(j->>'run_id',    'uuid')
  AND pg_input_is_valid(j->>'timestamp', 'timestamptz')
  AND j->>'event_type' IN ('run_start', 'file_attempt', 'file_abandoned', 'run_end')
  AND j->>'mode'       IN ('Test', 'Production', 'Historique', 'Synthetique');

-- 4) Insertion. ON CONFLICT (event_id) DO NOTHING = un événement déjà présent est ignoré.
WITH ins AS (
    INSERT INTO transfer_events (
        event_id, event_ts, event_type, run_id, flow, mode, host,
        status, folder, file_name, file_size, checksum, attempt,
        attempt_duration_ms, total_duration_ms, remote_size, error_message, target_path,
        source_path, total_files, folders, max_attempts,
        exit_code, files_ok, files_failed, files_total, raw)
    SELECT
        (j->>'event_id')::uuid,
        (j->>'timestamp')::timestamptz,
        j->>'event_type',
        (j->>'run_id')::uuid,
        normalize_flow(j->>'flow'),          -- ← seule modification importante
        j->>'mode',
        j->>'host',
        j->>'status',
        j->>'folder',
        j->>'file_name',
        (j->>'file_size')::bigint,
        j->>'checksum',
        (j->>'attempt')::integer,
        (j->>'attempt_duration_ms')::integer,
        (j->>'total_duration_ms')::integer,
        (j->>'remote_size')::bigint,
        j->>'error_message',
        j->>'target_path',
        j->>'source_path',
        (j->>'total_files')::integer,
        (j->>'folders')::integer,
        (j->>'max_attempts')::integer,
        (j->>'exit_code')::integer,
        (j->>'files_ok')::integer,
        (j->>'files_failed')::integer,
        (j->>'files_total')::integer,
        j
    FROM valid
    ON CONFLICT (event_id) DO NOTHING
    RETURNING 1
)
SELECT
    (SELECT lignes_lues    FROM ingest_stats)                              AS lignes_lues,
    (SELECT json_invalides FROM ingest_stats)                              AS json_invalides,
    (SELECT count(*) FROM parsed) - (SELECT count(*) FROM valid)           AS hors_contrat,
    (SELECT count(*) FROM ins)                                             AS inseres,
    (SELECT count(*) FROM valid)   - (SELECT count(*) FROM ins)            AS deja_presents;

COMMIT;