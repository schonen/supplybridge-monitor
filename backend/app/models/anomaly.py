"""anomaly.py : vocabulaire des anomalies (gravité, type, tris autorisés)."""
from enum import Enum

from ..core.domain import SEVERITIES, SEVERITY_RANK  # noqa: F401

Severity = Enum("Severity", {s: s for s in SEVERITIES}, type=str)


class AnomalyType(str, Enum):
    regle = "regle"                      # règle métier à seuil fixe
    zscore = "zscore"                    # écart statistique à la moyenne
    isolation_forest = "isolation_forest"  # modèle d'apprentissage automatique (combinaison rare de mesures)


class SortField(str, Enum):
    event_ts = "event_ts"          # date de l'incident (celle qui compte pour l'analyse)
    detected_at = "detected_at"    # date à laquelle le détecteur l'a trouvé
    score = "score"
    severity = "severity"


class SortOrder(str, Enum):
    desc = "desc"
    asc = "asc"


# Jamais de nom de colonne venant du client dans le SQL : on traduit par cette liste blanche.
SORT_COLUMNS = {"event_ts": "event_ts", "detected_at": "detected_at", "score": "score", "severity": "severity_rank"}
