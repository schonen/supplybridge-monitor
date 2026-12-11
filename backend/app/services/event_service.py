"""event_service.py : lecture des événements, des runs, de la santé des flux et de l'historique des détections."""
from ..db.base import fetch_all, fetch_one, filters_from, where_clause

# Colonnes exposées par l'API. « rows » (nombre de lignes d'un export SSIS) est extrait du JSON brut,
# uniquement s'il s'agit bien d'un entier (protège contre un contenu inattendu).
EVENT_COLUMNS = """
    event_id, event_ts, event_type, run_id, flow, mode, host, status, folder, file_name, file_size, attempt,
    attempt_duration_ms, total_duration_ms, error_message, files_ok, files_failed, files_total,
    CASE WHEN raw->>'rows' ~ '^[0-9]+$' THEN (raw->>'rows')::bigint END AS rows
"""

# Un run = son événement de début (run_start) rapproché de son événement de fin (run_end).
# LEFT JOIN : un run encore en cours, ou interrompu brutalement, n'a pas de fin ; il reste visible.
RUN_SQL = """
    SELECT s.run_id, s.flow, s.mode, s.host, s.event_ts AS started_at, e.event_ts AS ended_at, e.status,
           e.exit_code, e.files_ok, e.files_failed, e.files_total, e.total_duration_ms, e.error_message
    FROM transfer_events s
    LEFT JOIN transfer_events e ON e.run_id = s.run_id AND e.event_type = 'run_end'
"""


def list_events(cur, *, mode=None, flow=None, event_type=None, run_id=None, since=None, until=None,
                limit=50, offset=0):
    conditions, params = filters_from(mode=mode, flow=flow, event_type=event_type)
    if run_id:
        conditions.append("run_id = %(run_id)s")
        params["run_id"] = str(run_id)
    if since:
        conditions.append("event_ts >= %(since)s")
        params["since"] = since
    if until:
        conditions.append("event_ts < %(until)s")
        params["until"] = until
    where = where_clause(conditions)
    total = fetch_one(cur, f"SELECT COUNT(*) AS n FROM transfer_events {where}", params)["n"]
    params.update(limit=limit, offset=offset)
    items = fetch_all(
        cur, f"SELECT {EVENT_COLUMNS} FROM transfer_events {where} "
             f"ORDER BY event_ts DESC, event_id LIMIT %(limit)s OFFSET %(offset)s", params)
    return items, total


def list_runs(cur, *, mode=None, flow=None, status=None, since=None, until=None, limit=50, offset=0):
    conditions = ["s.event_type = 'run_start'"]
    params = {}
    for column, key, value in (("s.mode", "mode", mode), ("s.flow", "flow", flow), ("e.status", "status", status)):
        if value:
            conditions.append(f"{column} = %({key})s")
            params[key] = value
    if since:
        conditions.append("s.event_ts >= %(since)s")
        params["since"] = since
    if until:
        conditions.append("s.event_ts < %(until)s")
        params["until"] = until
    where = where_clause(conditions)
    total = fetch_one(cur, f"SELECT COUNT(*) AS n FROM ({RUN_SQL} {where}) r", params)["n"]
    params.update(limit=limit, offset=offset)
    items = fetch_all(
        cur, f"{RUN_SQL} {where} ORDER BY s.event_ts DESC, s.run_id LIMIT %(limit)s OFFSET %(offset)s", params)
    return items, total


def flow_health(cur, *, mode=None, flow=None):
    """Une ligne par (mode, flux) : dernier run, retard, échecs sur 7 jours, anomalies ouvertes (vue v_flow_health)."""
    conditions, params = filters_from(mode=mode, flow=flow)
    return fetch_all(cur, f"SELECT * FROM v_flow_health {where_clause(conditions)} ORDER BY mode, flow", params)


def list_detection_runs(cur, *, mode=None, flow=None, limit=50):
    """Historique des exécutions du détecteur (table ml_runs), les plus récentes d'abord."""
    conditions, params = filters_from(mode=mode, flow=flow)
    params["limit"] = limit
    return fetch_all(
        cur, f"SELECT * FROM ml_runs {where_clause(conditions)} ORDER BY started_at DESC, id DESC LIMIT %(limit)s",
        params)
