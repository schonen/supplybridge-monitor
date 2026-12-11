-- ============================================================
-- 009_role_api.sql : compte PostgreSQL dédié à l'API FastAPI (moindre privilège)
--
-- L'API ne se connecte PAS avec le propriétaire des tables. Le compte supervision_api peut :
--   - LIRE les tables et vues de supervision ;
--   - clôturer / rouvrir une anomalie (UPDATE limité à 4 colonnes) ;
--   - ajouter des anomalies et tracer une détection (INSERT), jamais en supprimer.
-- Il ne peut PAS modifier ni supprimer d'événements, ni changer le schéma.
--
-- Appliquée par scripts/db/migrate.sh, qui fournit le mot de passe (variable api_password) sans jamais l'écrire dans le dépôt.
-- Rejouable : si le rôle existe déjà, son mot de passe n'est pas modifié.
-- ============================================================
\set ON_ERROR_STOP on

SELECT format('CREATE ROLE supervision_api LOGIN PASSWORD %L', :'api_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supervision_api') \gexec

SELECT format('GRANT CONNECT ON DATABASE %I TO supervision_api', current_database()) \gexec
GRANT USAGE ON SCHEMA public TO supervision_api;

DO $$
DECLARE obj text;
BEGIN
    FOREACH obj IN ARRAY ARRAY['transfer_events', 'anomalies', 'ml_runs', 'v_file_attempts', 'v_runs',
                               'v_anomalies', 'v_anomalies_daily', 'v_anomalies_active', 'v_flow_health']
    LOOP
        IF to_regclass('public.' || obj) IS NOT NULL THEN
            EXECUTE format('GRANT SELECT ON public.%I TO supervision_api', obj);
        END IF;
    END LOOP;
END $$;

GRANT UPDATE (resolved, resolved_at, resolved_by, resolution_note) ON anomalies TO supervision_api;
GRANT INSERT ON anomalies, ml_runs TO supervision_api;
GRANT USAGE, SELECT ON SEQUENCE anomalies_id_seq, ml_runs_id_seq TO supervision_api;
