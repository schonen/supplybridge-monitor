-- ======================================================================================================
-- 016_remove_powerbi.sql : retrait des objets PostgreSQL créés pour Power BI
--
-- Les tableaux de bord sont désormais exclusivement ceux de Grafana. Cette migration supprime ce qui avait été
-- créé pour Power BI par les anciennes migrations 010 et 011 : les quatre vues v_pbi_* et le compte powerbi_ro.
-- Elle est sans effet sur une base qui ne les a jamais reçus (tout est protégé par IF EXISTS).
-- Aucune table ni vue utilisée par l'API ou par Grafana n'est touchée.
-- ======================================================================================================

DROP VIEW IF EXISTS v_pbi_files;        -- dépend de v_pbi_runs : à supprimer en premier
DROP VIEW IF EXISTS v_pbi_runs;
DROP VIEW IF EXISTS v_pbi_anomalies;
DROP VIEW IF EXISTS v_pbi_flow_health;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'powerbi_ro') THEN
        EXECUTE 'DROP OWNED BY powerbi_ro';
        EXECUTE 'DROP ROLE powerbi_ro';
    END IF;
END
$$;
