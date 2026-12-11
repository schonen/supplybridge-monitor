"""
detection_service.py : lance le détecteur (règles + z-score + Isolation Forest) en tâche de fond.

Un seul calcul à la fois (verrou) : deux détections simultanées sur les mêmes données n'apportent rien et
chargeraient la base pour rien. Pas de remise à zéro ici : l'API n'efface jamais d'anomalies (INSERT seulement).
"""
import logging
import threading

log = logging.getLogger("supervision.detection")
_lock = threading.Lock()


def try_acquire():
    """Prend le verrou sans attendre. Retourne False si une détection est déjà en cours."""
    return _lock.acquire(blocking=False)


def run_job(mode, flow, use_ml):
    """À exécuter en tâche de fond APRÈS try_acquire() ; libère toujours le verrou, même en cas d'erreur."""
    try:
        from ..ml.detector import run          # import tardif : numpy/scikit-learn ne sont chargés qu'au besoin
        code = run(mode, flow, reset=False, dry_run=False, use_ml=use_ml)
        log.info("detection %s/%s terminée (code %s)", mode, flow, code)
    except Exception:                           # noqa: BLE001 : on journalise, on ne casse pas le serveur
        log.exception("detection %s/%s en échec", mode, flow)
    finally:
        _lock.release()
