"""
schema_check.py : vérifie que la base contient ce dont l'API a besoin. Ne modifie JAMAIS le schéma.

Le schéma est géré par les migrations versionnées de backend/sql/migrations, appliquées de façon contrôlée
(voir scripts/db/migrate.sh et DEPLOYMENT.md). Au démarrage, l'API se contente de signaler ce qui manque.
"""

# objet SQL attendu -> à quoi il sert (affiché dans le message d'alerte)
REQUIRED = {
    "transfer_events": "table des événements",
    "anomalies": "table des anomalies",
    "v_file_attempts": "vue des tentatives d'envoi",
    "v_anomalies": "vue des anomalies (migration 005)",
    "v_anomalies_daily": "vue du comptage quotidien (migration 005)",
    "v_flow_health": "vue de santé des flux (migration 005)",
    "ml_runs": "trace des détections (migration 005)",
}


def schema_status(cur):
    """{objet: True/False} : l'objet existe-t-il dans le schéma public ?"""
    status = {}
    for name in REQUIRED:
        cur.execute("SELECT to_regclass(%s) IS NOT NULL AS ok", (f"public.{name}",))
        status[name] = bool(cur.fetchone()["ok"])
    return status


def missing_objects(status):
    """Liste lisible des objets absents."""
    return [f"{name} ({REQUIRED[name]})" for name, ok in status.items() if not ok]
