-- usage : psql ... -v mode=Synthetique -f backend\sql\calibration_anomalies.sql
\pset pager off

\echo
\echo === 1. Taux echec par run (runs de 50 tentatives ou plus) ===
WITH r AS (
  SELECT run_id, 100.0 * COUNT(*) FILTER (WHERE status = 'echec') / COUNT(*) AS taux
  FROM v_file_attempts WHERE mode = :'mode'
  GROUP BY run_id HAVING COUNT(*) >= 50
)
SELECT COUNT(*) AS nb_runs,
       ROUND(MIN(taux), 1) AS min,
       ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY taux::float8))::numeric, 1) AS p50,
       ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY taux::float8))::numeric, 1) AS p90,
       ROUND((PERCENTILE_CONT(0.95) WITHIN GROUP (ORDER BY taux::float8))::numeric, 1) AS p95,
       ROUND(MAX(taux), 1) AS max,
       ROUND(AVG(taux), 1) AS moyenne,
       ROUND(STDDEV_SAMP(taux), 1) AS ecart_type
FROM r;

\echo
\echo === 2. Tentatives par fichier ===
WITH f AS (
  SELECT run_id, file_name, MAX(attempt) AS n
  FROM v_file_attempts WHERE mode = :'mode' GROUP BY run_id, file_name
)
SELECT COUNT(*) AS fichiers, ROUND(AVG(n), 2) AS moyenne, MAX(n) AS max,
       COUNT(*) FILTER (WHERE n >= 11) AS ge_11,
       COUNT(*) FILTER (WHERE n >= 20) AS ge_20,
       COUNT(*) FILTER (WHERE n >= 30) AS ge_30
FROM f;

\echo
\echo === 3. Taux echec par heure LOCALE (Africa/Douala) ===
SELECT EXTRACT(HOUR FROM event_ts AT TIME ZONE 'Africa/Douala')::int AS heure,
       COUNT(*) AS tentatives,
       COUNT(DISTINCT run_id) AS runs,
       ROUND(100.0 * COUNT(*) FILTER (WHERE status = 'echec') / COUNT(*), 1) AS taux_echec_pct
FROM v_file_attempts WHERE mode = :'mode'
GROUP BY 1 ORDER BY 1;

\echo
\echo === 4. Taux echec par jour ISO (1 = lundi ... 7 = dimanche) ===
SELECT EXTRACT(ISODOW FROM event_ts AT TIME ZONE 'Africa/Douala')::int AS jour_iso,
       COUNT(DISTINCT run_id) AS runs,
       COUNT(*) AS tentatives,
       ROUND(100.0 * COUNT(*) FILTER (WHERE status = 'echec') / COUNT(*), 1) AS taux_echec_pct
FROM v_file_attempts WHERE mode = :'mode'
GROUP BY 1 ORDER BY 1;

\echo
\echo === 5. Duree des runs non vides (minutes) ===
SELECT COUNT(*) AS runs,
       ROUND(MIN(total_duration_ms) / 60000.0, 1) AS min,
       ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY total_duration_ms))::numeric / 60000.0, 1) AS p50,
       ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY total_duration_ms))::numeric / 60000.0, 1) AS p90,
       ROUND(MAX(total_duration_ms) / 60000.0, 1) AS max
FROM transfer_events
WHERE event_type = 'run_end' AND mode = :'mode' AND COALESCE(files_ok, 0) > 0;