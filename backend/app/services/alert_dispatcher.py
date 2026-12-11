"""
alert_dispatcher.py : décide QUELLES anomalies sont signalées par e-mail, et ne les marque « traitées » qu'une fois
l'e-mail réellement parti.

Principe (modèle de la « boîte d'envoi ») :
  - Chaque anomalie porte une colonne notified_at. Vide = l'alerte reste à traiter.
  - Après chaque analyse, ce module relit en base TOUTES les alertes en attente du mode analysé, pas seulement les
    anomalies qui viennent d'être insérées. Une panne SMTP ne fait donc rien perdre : l'alerte est retentée à
    l'analyse suivante.
  - Une alerte est écartée (marquée traitée sans e-mail) si elle est sous le seuil de gravité, trop ancienne
    (ALERT_MAX_AGE_HOURS) ou issue d'un rechargement --reset : plus rien ne sera envoyé pour elle.
  - Si la messagerie n'est pas configurée, rien n'est touché : les alertes restent en attente jusqu'à sa mise en service
    (dans la limite de ALERT_MAX_AGE_HOURS).

Module volontairement séparé de notification_service.py : ce dernier ne sait que construire et envoyer un message,
celui-ci ne sait que « qui, quand, une seule fois ».
"""
import logging
from datetime import datetime, timedelta, timezone

from ..core.config import get_settings
from ..core.domain import SEVERITY_RANK
from ..ml.db import claim_pending_alerts, get_connection, mark_notified
from .notification_service import AlertItem, notify_new_anomalies

log = logging.getLogger("supervision.alerts")


def dispatch_pending_alerts(mode, *, send=True, settings=None):
    """
    Traite les alertes en attente du mode donné. Retourne le nombre d'anomalies signalées par e-mail.

    send=False : on se contente de marquer les alertes comme traitées, sans rien envoyer (utilisé après --reset,
    qui recrée des anomalies déjà connues des opérateurs).
    """
    settings = settings or get_settings()
    severity_floor = SEVERITY_RANK.get(settings.alert_min_severity, SEVERITY_RANK["critical"])
    oldest_allowed = datetime.now(timezone.utc) - timedelta(hours=settings.alert_max_age_hours)

    conn = get_connection()
    try:
        with conn.cursor() as cur:
            pending = claim_pending_alerts(cur, mode)
            if not pending:
                return 0

            to_send, to_discard = [], []
            for row in pending:
                too_old = row["detected_at"] < oldest_allowed
                too_low = SEVERITY_RANK.get(row["severity"], 0) < severity_floor
                (to_discard if (too_old or too_low or not send) else to_send).append(row)

            expired = [r for r in to_discard if r["detected_at"] < oldest_allowed and send]
            if expired:
                log.warning(
                    "%d anomalie(s) trop ancienne(s) (> %d h) : alerte abandonnée.",
                    len(expired),
                    settings.alert_max_age_hours,
                )

            sent = []
            if to_send:
                items = [
                    AlertItem(
                        mode=r["mode"],
                        flow=r["flow"],
                        severity=r["severity"],
                        rule_name=r["rule_name"],
                        description=r["description"] or "",
                    )
                    for r in to_send
                ]
                # notify_new_anomalies retourne False si la messagerie est absente ou en panne :
                # dans ce cas les alertes restent en attente et seront retentées à la prochaine analyse.
                if notify_new_anomalies(items, settings):
                    sent = to_send
                else:
                    log.warning(
                        "%d alerte(s) en attente, nouvelle tentative à la prochaine analyse.",
                        len(to_send),
                    )

            mark_notified(cur, [r["id"] for r in to_discard + sent])
            conn.commit()
            return len(sent)
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()