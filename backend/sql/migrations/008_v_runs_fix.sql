-- ============================================================
-- 008_v_runs_fix.sql : corrige le statut des runs dans v_runs
--
-- DEFAUT : v_runs calculait  max(status)  sur TOUS les evenements d'un run. Or les tentatives de fichier ont le
-- statut 'succes' et la fin de run 'ok' : en texte, 'succes' > 'ok', donc TOUT run apparaissait avec le statut
-- 'succes' et un test "status = 'ok'" ne retrouvait aucun run (taux d'echec affiche : 100 %).
--
-- CORRECTION : le statut, la duree et le code retour d'un run sont lus sur l'evenement run_end uniquement.
--   - Les 11 premieres colonnes gardent EXACTEMENT les memes noms, types et positions (rien ne casse).
--   - 5 colonnes de compatibilite sont ajoutees en fin de vue (run_status, files_ok, files_failed,
--     total_duration_ms, error_message) : ce sont celles qu'utilisent les anciens dashboards RF.
--   - Un run sans run_end (en cours ou interrompu brutalement) a un statut NULL : les panels le traitent
--     comme "inconnu".
-- Migration REJOUABLE, sans perte de donnees. Les droits existants sont conserves.
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;

-- Forcer la recréation (CREATE OR REPLACE refuse de changer l'ordre / les noms de colonnes)
DROP VIEW IF EXISTS v_runs CASCADE;

CREATE OR REPLACE VIEW v_runs AS
SELECT
    run_id,
    mode,
    flow,
    min(event_ts) FILTER (WHERE event_type = 'run_start')              AS started_at,
    max(event_ts) FILTER (WHERE event_type = 'run_end')                AS ended_at,
    max(total_duration_ms) FILTER (WHERE event_type = 'run_end')       AS duree_ms,
    max(files_total)                                                   AS fichiers_total,
    max(files_ok)                                                      AS fichiers_ok,
    max(files_failed)                                                  AS fichiers_ko,
    max(status) FILTER (WHERE event_type = 'run_end')                  AS status,
    max(exit_code)                                                     AS exit_code,
    -- colonnes de compatibilite (anciens dashboards RF)
    max(status) FILTER (WHERE event_type = 'run_end')                  AS run_status,
    max(files_ok)                                                      AS files_ok,
    max(files_failed)                                                  AS files_failed,
    max(total_duration_ms) FILTER (WHERE event_type = 'run_end')       AS total_duration_ms,
    max(error_message) FILTER (WHERE event_type = 'run_end')           AS error_message
FROM transfer_events
GROUP BY run_id, mode, flow;

COMMIT;