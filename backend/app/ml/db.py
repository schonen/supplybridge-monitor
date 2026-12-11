"""
db.py (détecteur) : accès PostgreSQL et écriture des anomalies.

Le détecteur est un programme indépendant de l'API (ligne de commande, service planifié ou tâche de fond) : il ouvre sa
propre connexion, avec les mêmes paramètres (variables DB_*). Règles de conception :
  - Une analyse porte toujours sur UN couple (mode, flux) : les flux ne se mélangent jamais
    (la moyenne des échecs de RF n'a pas de sens pour un flux SSIS).
  - psycopg2 est importé à la demande : rules.py, zscore.py... restent importables et testables sans base de données.
  - Le détecteur n'écrit que dans `anomalies` et `ml_runs` ; il ne modifie jamais les événements.
"""
from dataclasses import dataclass, field
from typing import Optional

from ..core.config import get_settings
from ..core.domain import ALL_FLOWS, DEFAULT_FLOW, FLOWS, MODES  # noqa: F401  (réexportés pour le détecteur)

TIMEZONE = get_settings().timezone


@dataclass
class Anomaly:
    """Une anomalie détectée, avant écriture en base."""
    anomaly_type: str            # regle | zscore | isolation_forest
    rule_name: str               # nom de la règle ou du détecteur (ex. retry_excessif)
    severity: str                # low | medium | high | critical
    score: float                 # mesure de l'écart (dépend de la règle : %, z-score, score 0..1...)
    description: str             # phrase lisible par un humain
    mode: str
    run_id: str                  # exécution concernée
    event_id: Optional[str] = None   # événement précis concerné (sert à dater l'incident)
    details: dict = field(default_factory=dict)   # données chiffrées pour l'analyse (JSON)
    flow: str = DEFAULT_FLOW


def get_connection():
    """Connexion PostgreSQL du détecteur (lignes sous forme de dictionnaires)."""
    import psycopg2
    from psycopg2.extras import RealDictCursor
    from ..db.session import connection_kwargs
    kwargs = connection_kwargs()
    kwargs.pop("options", None)       # pas de limite de 30 s : une analyse complète peut durer plus longtemps
    return psycopg2.connect(cursor_factory=RealDictCursor, **kwargs)


def flows_in_mode(cur, mode):
    """Flux ayant des événements pour ce mode (sert à --flow ALL)."""
    cur.execute("SELECT DISTINCT flow FROM transfer_events WHERE mode = %s ORDER BY flow", (mode,))
    return [r["flow"] for r in cur.fetchall()]


def run_end_event_ids(cur, mode, flow):
    """{run_id: event_id du run_end}. Sert à dater les anomalies de niveau « run »."""
    cur.execute(
        "SELECT run_id, event_id FROM transfer_events "
        "WHERE event_type = 'run_end' AND mode = %s AND flow = %s",
        (mode, flow))
    return {str(r["run_id"]): str(r["event_id"]) for r in cur.fetchall()}


def reset_anomalies(cur, mode, flow):
    """Supprime les anomalies NON résolues du couple (mode, flux) ; les résolues sont conservées."""
    cur.execute("DELETE FROM anomalies WHERE mode = %s AND flow = %s AND resolved = FALSE", (mode, flow))
    return cur.rowcount


def save_anomalies(cur, anomalies):
    """
    Insère les anomalies ; les doublons sont ignorés (index uniques de la migration 003 + ON CONFLICT DO NOTHING).
    Retourne la liste des anomalies RÉELLEMENT insérées, c'est-à-dire les nouvelles : c'est elle qui alimente les
    notifications, pour qu'une anomalie déjà connue ne soit jamais re-signalée à chaque analyse.
    """
    from psycopg2.extras import Json
    inserted = []
    for a in anomalies:
        cur.execute(
            """
            INSERT INTO anomalies (event_id, run_id, mode, flow, anomaly_type, rule_name,
                                   score, severity, description, details)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT DO NOTHING
            """,
            (a.event_id, a.run_id, a.mode, a.flow, a.anomaly_type, a.rule_name,
             round(a.score, 4), a.severity, a.description, Json(a.details)))
        if cur.rowcount == 1:
            inserted.append(a)
    return inserted


def log_detection_run(cur, mode, flow, n_events, n_rules, n_zscore, n_ml, n_inserted, duration_ms, params):
    """Trace l'exécution du détecteur dans ml_runs (si la migration 005 est appliquée ; sinon, ignoré)."""
    from psycopg2.extras import Json
    cur.execute("SELECT to_regclass('public.ml_runs') IS NOT NULL AS ok")
    if not cur.fetchone()["ok"]:
        return False
    cur.execute(
        """
        INSERT INTO ml_runs (mode, flow, n_events, n_rules, n_zscore, n_ml, n_inserted, duration_ms, params)
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
        """,
        (mode, flow, n_events, n_rules, n_zscore, n_ml, n_inserted, duration_ms, Json(params)))
    return True


def claim_pending_alerts(cur, mode):
    """
    Anomalies du mode dont l'alerte n'a pas encore été traitée (notified_at vide), les plus anciennes d'abord.
    FOR UPDATE SKIP LOCKED : les lignes lues sont verrouillées jusqu'à la fin de la transaction, et un second
    processus qui lirait en même temps (analyse manuelle et planificateur, par exemple) les ignore au lieu de les
    lire aussi. Deux messages pour la même anomalie sont ainsi impossibles.
    """
    cur.execute(
        """
        SELECT id, mode, flow, severity, rule_name, description, detected_at
          FROM anomalies
         WHERE notified_at IS NULL AND mode = %s
         ORDER BY detected_at
           FOR UPDATE SKIP LOCKED
        """,
        (mode,))
    return cur.fetchall()


def mark_notified(cur, anomaly_ids):
    """Note que l'alerte de ces anomalies est traitée (envoyée, ou volontairement écartée)."""
    if not anomaly_ids:
        return 0
    cur.execute(
        "UPDATE anomalies SET notified_at = now() WHERE id = ANY(%s) AND notified_at IS NULL",
        (list(anomaly_ids),)
    )
    return cur.rowcount