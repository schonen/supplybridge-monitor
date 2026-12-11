-- 015_v_runs_etat.sql : statut RÉEL d'un run, utilisable par tous les panneaux Grafana
--
-- PROBLÈME : v_runs.status vient de l'événement run_end. Un script arrêté brutalement (tâche tuée, coupure,
-- redémarrage du serveur) n'écrit jamais run_end : son statut reste NULL. Conséquences mesurées :
--   * status != 'ok'  vaut NULL (donc faux) : le run planté n'est compté ni comme réussi, ni comme échoué ;
--   * les taux d'échec sont sous-estimés ;
--   * un run encore en cours a lui aussi un statut NULL.
--
-- SOLUTION : la colonne « etat »
--   ok | partiel | interrompu | erreur   statut écrit par le script (run_end)
--   en_cours                            début sans fin depuis moins de 6 h (le délai maximal d'un run est de 4 h)
--   interrompu                          début sans fin depuis plus de 6 h : le script a planté
--   NULL                                pas de run_start (événements de fin seuls) : ignoré par les panneaux
CREATE OR REPLACE VIEW v_runs_etat AS
SELECT r.*,
       CASE
           WHEN r.status IS NOT NULL                           THEN r.status
           WHEN r.started_at IS NULL                           THEN NULL
           WHEN r.started_at < now() - interval '6 hours'      THEN 'interrompu'
           ELSE 'en_cours'
       END AS etat
FROM v_runs r;

-- Lecture seule pour Grafana et l'API (rôles créés par les migrations 009 et 012 ; ignorés s'ils n'existent pas)
DO $$
DECLARE role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['grafana_ro', 'supervision_api'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('GRANT SELECT ON v_runs_etat TO %I', role_name);
        END IF;
    END LOOP;
END $$;