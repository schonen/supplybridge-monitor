-- =====================================================================================================
-- Validation AVANT déploiement des dashboards Grafana, sur la base de PRODUCTION (lecture seule).
-- Exécution :  psql -h <hôte> -U grafana_ro -d supervision -f scripts/grafana/validate_production.sql
-- (se connecter avec le compte grafana_ro : c'est celui que Grafana utilisera, les droits sont ainsi testés aussi)
-- Chaque section dit ce qu'il faut observer. Rien n'est modifié.
-- =====================================================================================================
\echo '== 1. Objets et colonnes utilisés par les dashboards : TOUTE ligne « MANQUANT » est à corriger avant déploiement'
WITH attendu(obj, col) AS (VALUES
 ('transfer_events','event_ts'),('transfer_events','event_type'),('transfer_events','status'),('transfer_events','mode'),
 ('transfer_events','flow'),('transfer_events','run_id'),('transfer_events','raw'),
 ('v_runs','run_id'),('v_runs','flow'),('v_runs','mode'),('v_runs','started_at'),('v_runs','ended_at'),('v_runs','status'),('v_runs','duree_ms'),
 ('v_runs_etat','flow'),('v_runs_etat','mode'),('v_runs_etat','started_at'),('v_runs_etat','etat'),('v_runs_etat','exit_code'),
 ('v_runs_etat','fichiers_ok'),('v_runs_etat','fichiers_ko'),('v_runs_etat','duree_ms'),
 ('v_file_attempts','event_ts'),('v_file_attempts','status'),('v_file_attempts','attempt'),('v_file_attempts','attempt_duration_ms'),
 ('v_file_attempts','mode'),('v_file_attempts','flow'),
 ('v_anomalies','detected_at'),('v_anomalies','flow'),('v_anomalies','rule_name'),('v_anomalies','severity'),('v_anomalies','score'),
 ('v_anomalies','description'),('v_anomalies','resolved'),('v_anomalies','mode'),
 ('v_anomalies','file_name'))   -- file_name : déduit de frontend/src/types.ts (interface Anomaly), à CONFIRMER ici
SELECT a.obj, a.col, CASE WHEN c.column_name IS NULL THEN 'MANQUANT' ELSE 'ok' END AS etat
FROM attendu a LEFT JOIN information_schema.columns c ON c.table_name = a.obj AND c.column_name = a.col
WHERE c.column_name IS NULL ORDER BY 1, 2;
-- Résultat attendu : 0 ligne. Si file_name manque : retirer la colonne "Fichier" des requêtes « Anomalies ouvertes ».

\echo '== 2. Flux, modes, événements et statuts réellement présents'
SELECT mode, flow, event_type, status, count(*) AS n, min(event_ts) AS premier, max(event_ts) AS dernier
FROM transfer_events GROUP BY 1,2,3,4 ORDER BY 1,2,3,4;
-- Attendus : 8 codes de flux (RF, OA_PDF, FACTURES_PHYSIQUES, FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS).
-- Vérifier : statuts 'succes' / 'echec' / 'ignore' ; événements 'file_attempt' / 'file_abandoned'.
-- Quels flux émettent 'ignore' ? (sinon « Déjà présents et vérifiés » restera N/A pour eux : normal.)

\echo '== 3. Codes de flux inconnus (doit être vide)'
SELECT flow, count(*) FROM transfer_events
WHERE flow IS NULL OR flow NOT IN ('RF','OA_PDF','FACTURES_PHYSIQUES','FACTURES','OA_HEADS','OA_LINES','FOURNISSEURS','OPERATEURS')
GROUP BY 1;

\echo '== 4. Clés JSON disponibles par flux (repérer le nom de fichier, les lignes, le message d erreur, le SHA-256)'
SELECT flow, k AS cle_raw, count(*) AS n FROM transfer_events, LATERAL jsonb_object_keys(raw) AS k
GROUP BY 1,2 ORDER BY 1,3 DESC;
-- 'rows' doit exister pour les 5 CSV (volumes). Noter la clé du nom de fichier : elle permettrait un filtre dédié.

\echo '== 5. SÉPARATION des flux : extensions de fichiers trouvées dans chaque flux (aucune ligne hors-norme attendue)'
SELECT flow,
       lower((regexp_match(raw::text, '\.(pdf|tiff?|csv)\M', 'i'))[1]) AS extension, count(*) AS n
FROM transfer_events WHERE event_type = 'file_attempt' GROUP BY 1,2 ORDER BY 1,2;
-- Attendu : OA_PDF et RF -> pdf ; FACTURES_PHYSIQUES -> tif/tiff ; les 5 CSV -> csv. Toute autre combinaison = mélange à corriger À LA SOURCE (script).

\echo '== 6. Fraîcheur : dernier événement et dernier run par flux'
SELECT f.flow, f.mode, f.last_event, r.last_run, round(EXTRACT(EPOCH FROM now() - f.last_event)/3600.0, 1) AS age_h
FROM (SELECT flow, mode, max(event_ts) AS last_event FROM transfer_events GROUP BY 1,2) f
LEFT JOIN (SELECT flow, mode, max(started_at) AS last_run FROM v_runs GROUP BY 1,2) r USING (flow, mode) ORDER BY 1,2;
-- Attendu en production : age_h < 36 pour les flux quotidiens (seuil des alertes).

\echo '== 7. États de runs et codes de sortie'
SELECT flow, etat, count(*) AS n, min(exit_code) AS code_min, max(exit_code) AS code_max FROM v_runs_etat GROUP BY 1,2 ORDER BY 1,2;
-- Valeurs d etat attendues par les dashboards : ok, en_cours, partiel, interrompu, erreur (sinon compléter les mappings).

\echo '== 8. Fichiers transférés par mois et par flux (à comparer aux tableaux de bord Grafana)'
SELECT date_trunc('month', event_ts AT TIME ZONE 'Africa/Douala') AS mois, flow,
       count(*) FILTER (WHERE status = 'succes') AS transferes,
       count(*) FILTER (WHERE status = 'ignore') AS deja_presents,
       count(*) FILTER (WHERE status = 'echec')  AS tentatives_echec
FROM v_file_attempts WHERE mode = 'Production' GROUP BY 1,2 ORDER BY 1 DESC, 2;

\echo '== 9. Volumes (dimensionnement) : nombre de lignes à scanner'
SELECT 'transfer_events' AS objet, count(*) FROM transfer_events UNION ALL SELECT 'v_runs', count(*) FROM v_runs
UNION ALL SELECT 'v_file_attempts', count(*) FROM v_file_attempts UNION ALL SELECT 'v_anomalies', count(*) FROM v_anomalies;
-- Si transfer_events dépasse quelques millions de lignes : vérifier un index sur (mode, flow, event_ts) et relever les temps de requête dans Grafana (Query inspector).
