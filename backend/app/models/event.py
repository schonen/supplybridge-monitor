"""
event.py : vocabulaire des événements. Pas d'ORM : ces énumérations servent à VALIDER les paramètres des routes
et à documenter l'API (Swagger). Les valeurs viennent de core.domain, la même source que le détecteur.
"""
from enum import Enum

from ..core.domain import ALL_FLOWS, FLOWS, FLOWS_WITH_ALL, MODES  # noqa: F401  (réexportés pour les routes)

Mode = Enum("Mode", {m: m for m in MODES}, type=str)
Flow = Enum("Flow", {f: f for f in FLOWS}, type=str)


class EventType(str, Enum):
    run_start = "run_start"            # début d'une exécution
    file_attempt = "file_attempt"      # une tentative d'envoi d'un fichier (succès ou échec)
    file_abandoned = "file_abandoned"  # fichier abandonné après trop d'échecs
    run_end = "run_end"                # fin d'une exécution (statut global)
