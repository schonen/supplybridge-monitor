"""
anomaly_service.py : lecture et clôture des anomalies.

Toutes les requêtes sont paramétrées (%(nom)s). Aucun nom de colonne ne vient du client : les tris passent par
la liste blanche SORT_COLUMNS.

Deux filtres de gravité existent :
  - `severity`      : correspondance EXACTE (« medium » -> uniquement medium)
  - `severity_min`  : « cette gravité et au-dessus » (« medium » -> medium, high, critical)
Si les deux sont fournis, `severity` l'emporte.
"""
from ..core.domain import SEVERITY_RANK
from ..db.base import fetch_all, fetch_one, filters_from, where_clause
from ..models.anomaly import SORT_COLUMNS


def _filters(*, mode=None, flow=None, severity=None, severity_min=None, rule_name=None, anomaly_type=None,
             resolved=None, since=None, until=None, run_id=None):
    """Construit la clause WHERE (liste de conditions) et le dictionnaire de paramètres."""
    conditions, params = filters_from(mode=mode, flow=flow, rule_name=rule_name, anomaly_type=anomaly_type,
                                      resolved=resolved)
    if severity:
        conditions.append("severity = %(severity)s")
        params["severity"] = severity
    elif severity_min:
        conditions.append("severity_rank >= %(rank)s")
        params["rank"] = SEVERITY_RANK[severity_min]
    if run_id:
        conditions.append("run_id = %(run_id)s")
        params["run_id"] = str(run_id)
    if since:
        conditions.append("event_ts >= %(since)s")
        params["since"] = since
    if until:
        conditions.append("event_ts < %(until)s")
        params["until"] = until
    return conditions, params


def list_anomalies(cur, *, mode=None, flow=None, severity=None, severity_min=None, rule_name=None,
                   anomaly_type=None, resolved=None, since=None, until=None, run_id=None,
                   sort="event_ts", order="desc", limit=50, offset=0):
    """Page d'anomalies + nombre total correspondant aux filtres (pour la pagination)."""
    conditions, params = _filters(mode=mode, flow=flow, severity=severity, severity_min=severity_min,
                                  rule_name=rule_name, anomaly_type=anomaly_type, resolved=resolved,
                                  since=since, until=until, run_id=run_id)
    where = where_clause(conditions)
    total = fetch_one(cur, f"SELECT COUNT(*) AS n FROM v_anomalies {where}", params)["n"]
    direction = "ASC" if order == "asc" else "DESC"
    column = SORT_COLUMNS[sort]            # liste blanche : jamais une valeur brute du client
    params.update(limit=limit, offset=offset)
    items = fetch_all(
        cur,
        f"SELECT * FROM v_anomalies {where} ORDER BY {column} {direction}, anomaly_id DESC "
        f"LIMIT %(limit)s OFFSET %(offset)s", params)
    return items, total


def get_anomaly(cur, anomaly_id):
    return fetch_one(cur, "SELECT * FROM v_anomalies WHERE anomaly_id = %(id)s", {"id": anomaly_id})


def resolve(cur, anomaly_id, resolved_by, note):
    """Clôture une anomalie ouverte. Retourne la ligne mise à jour, ou None si elle est déjà close."""
    cur.execute(
        """
        UPDATE anomalies
           SET resolved = TRUE, resolved_at = now(), resolved_by = %(by)s, resolution_note = %(note)s
         WHERE id = %(id)s AND resolved = FALSE
        RETURNING id
        """,
        {"id": anomaly_id, "by": resolved_by, "note": note})
    row = cur.fetchone()
    cur.connection.commit()
    return get_anomaly(cur, anomaly_id) if row else None


def reopen(cur, anomaly_id):
    """Rouvre une anomalie clôturée. Retourne la ligne, ou None si elle était déjà ouverte."""
    cur.execute(
        """
        UPDATE anomalies SET resolved = FALSE, resolved_at = NULL, resolved_by = NULL
         WHERE id = %(id)s AND resolved = TRUE
        RETURNING id
        """,
        {"id": anomaly_id})
    row = cur.fetchone()
    cur.connection.commit()
    return get_anomaly(cur, anomaly_id) if row else None


def summary(cur, *, mode=None, flow=None, open_only=True):
    """Nombre d'anomalies par flux et gravité (tableau de bord)."""
    conditions, params = filters_from(mode=mode, flow=flow)
    if open_only:
        conditions.append("resolved = FALSE")
    return fetch_all(
        cur,
        f"SELECT flow, severity, COUNT(*)::int AS n FROM v_anomalies {where_clause(conditions)} "
        f"GROUP BY flow, severity ORDER BY flow, MIN(severity_rank) DESC", params)


def daily(cur, *, mode=None, flow=None, since=None, until=None):
    """Nombre d'anomalies par jour local (date de l'incident), flux et gravité."""
    conditions, params = filters_from(mode=mode, flow=flow)
    if since:
        conditions.append("day_local >= %(since)s")
        params["since"] = since
    if until:
        conditions.append("day_local < %(until)s")
        params["until"] = until
    return fetch_all(
        cur,
        f"SELECT day_local, flow, severity, SUM(n)::int AS n, SUM(n_open)::int AS n_open "
        f"FROM v_anomalies_daily {where_clause(conditions)} GROUP BY day_local, flow, severity "
        f"ORDER BY day_local DESC, flow", params)
