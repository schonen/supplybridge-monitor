-- ============================================================
-- 012_role_grafana.sql : compte PostgreSQL en LECTURE SEULE pour Grafana (moindre privilège)
--
-- Grafana lit les événements, les exécutions et les anomalies pour ses tableaux de bord ET ses règles d'alerte.
-- Le compte grafana_ro :
--   - ne peut rien écrire (transactions en lecture seule, aucun droit d'écriture) ;
--   - ne voit pas la table tampon staging_events_raw.
--
-- Appliquée par scripts/db/migrate.sh, qui fournit le mot de passe (variable grafana_password).
-- Rejouable : si le rôle existe déjà, son mot de passe n'est pas modifié.
-- ============================================================
\set ON_ERROR_STOP on

SELECT format('CREATE ROLE grafana_ro LOGIN PASSWORD %L', :'grafana_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana_ro') \gexec

ALTER ROLE grafana_ro SET default_transaction_read_only = on;
SELECT format('GRANT CONNECT ON DATABASE %I TO grafana_ro', current_database()) \gexec
GRANT USAGE ON SCHEMA public TO grafana_ro;

-- Les dashboards et les alertes interrogent aussi v_anomalies et v_flow_health : sans ces droits, ces panneaux
-- répondraient « permission denied ».
DO $$
DECLARE obj text;
BEGIN
    FOREACH obj IN ARRAY ARRAY['transfer_events', 'v_runs', 'v_file_attempts',
                               'v_anomalies', 'v_anomalies_daily', 'v_flow_health', 'ml_runs']
    LOOP
        IF to_regclass('public.' || obj) IS NOT NULL THEN
            EXECUTE format('GRANT SELECT ON public.%I TO grafana_ro', obj);
        ELSE
            RAISE NOTICE 'objet absent, ignoré : %', obj;
        END IF;
    END LOOP;
END $$;
