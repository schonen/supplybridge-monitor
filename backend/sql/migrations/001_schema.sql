-- ============================================================
-- 001_schema.sql : base de supervision du flux RF (PostgreSQL 16+)
-- Peut etre rejoue sans risque (IF NOT EXISTS / OR REPLACE).
-- ============================================================

-- ------------------------------------------------------------
-- Table principale : UNE LIGNE PAR EVENEMENT emis par Transfert-RF.ps1
-- (contrat d'evenements : run_start, file_attempt, file_abandoned, run_end)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS transfer_events (
    -- Identite et dates
    event_id            uuid        PRIMARY KEY,          -- cle d'idempotence : un evenement n'entre qu'une fois
    event_ts            timestamptz NOT NULL,             -- heure de l'evenement, fuseau conserve
    event_type          text        NOT NULL
        CHECK (event_type IN ('run_start', 'file_attempt', 'file_abandoned', 'run_end')),
    run_id              uuid        NOT NULL,             -- une execution du script = un run_id
    flow                text        NOT NULL DEFAULT 'RF',
    mode                text        NOT NULL
        CHECK (mode IN ('Test', 'Production', 'Historique')),
    host                text,

    -- Evenements fichier (file_attempt / file_abandoned)
    status              text,                             -- succes | echec | abandon | ok | partiel | interrompu | erreur
    folder              text,                             -- dossier source (AAAA-MM-JJ)
    file_name           text,
    file_size           bigint,
    checksum            text,                             -- SHA-256 calcule AVANT envoi (tracabilite)
    attempt             integer,
    attempt_duration_ms integer,                          -- duree de CETTE tentative
    total_duration_ms   integer,                          -- duree cumulee pour le fichier (ou pour le run)
    remote_size         bigint,                           -- taille relevee sur le serveur apres envoi
    error_message       text,
    target_path         text,

    -- Evenement run_start
    source_path         text,
    total_files         integer,
    folders             integer,
    max_attempts        integer,

    -- Evenement run_end
    exit_code           integer,
    files_ok            integer,
    files_failed        integer,
    files_total         integer,

    -- Tracabilite
    raw                 jsonb       NOT NULL,             -- l'evenement tel quel : rien n'est perdu si le contrat evolue
    ingested_at         timestamptz NOT NULL DEFAULT now(),

    -- Coherence minimale
    CONSTRAINT file_event_has_file CHECK
        (event_type NOT IN ('file_attempt', 'file_abandoned') OR file_name IS NOT NULL),
    CONSTRAINT run_end_has_exit_code CHECK
        (event_type <> 'run_end' OR exit_code IS NOT NULL)
);

-- Index : seulement ceux dont les requetes de Grafana auront besoin
CREATE INDEX IF NOT EXISTS idx_events_ts       ON transfer_events (event_ts);
CREATE INDEX IF NOT EXISTS idx_events_run      ON transfer_events (run_id);
CREATE INDEX IF NOT EXISTS idx_events_type_ts  ON transfer_events (event_type, event_ts);

-- ------------------------------------------------------------
-- Table tampon pour l'import : une ligne texte = une ligne du fichier JSONL
-- (UNLOGGED : pas de journal d'ecriture, elle est videe a chaque import)
-- ------------------------------------------------------------
CREATE UNLOGGED TABLE IF NOT EXISTS staging_events_raw (
    line text
);

-- ------------------------------------------------------------
-- Vues : on les droppe d'abord pour permettre un CREATE OR REPLACE
-- même si la liste des colonnes a évolué (PostgreSQL refuse sinon).
-- Les tables et les données ne sont PAS touchées.
-- ------------------------------------------------------------
DROP VIEW IF EXISTS v_file_attempts CASCADE;
DROP VIEW IF EXISTS v_runs CASCADE;

-- ------------------------------------------------------------
-- Vue : une ligne par execution (run).
-- Part de la liste des run_id pour ne PAS perdre les runs en erreur precoce,
-- qui n'ont pas de run_start (ex. secret absent, dossier source inaccessible).
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_runs AS
SELECT
    r.run_id,
    COALESCE(s.mode, e.mode)            AS mode,
    COALESCE(s.event_ts, e.event_ts)    AS started_at,
    e.event_ts                          AS ended_at,
    s.total_files,
    s.folders,
    COALESCE(e.status, 'en_cours')      AS run_status,
    e.exit_code,
    e.files_ok,
    e.files_failed,
    e.total_duration_ms,
    e.error_message
FROM (SELECT DISTINCT run_id FROM transfer_events) r
LEFT JOIN transfer_events s ON s.run_id = r.run_id AND s.event_type = 'run_start'
LEFT JOIN transfer_events e ON e.run_id = r.run_id AND e.event_type = 'run_end';

-- ------------------------------------------------------------
-- Vue : une ligne par tentative d'envoi (succes ou echec)
-- ------------------------------------------------------------
CREATE OR REPLACE VIEW v_file_attempts AS
SELECT
    event_id, event_ts, run_id, mode, folder, file_name, file_size,
    attempt, status, attempt_duration_ms, total_duration_ms, remote_size, error_message
FROM transfer_events
WHERE event_type = 'file_attempt';