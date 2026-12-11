"""
scheduler.py : exécute la détection d'anomalies à intervalle régulier (service « detector » de docker-compose).

Pourquoi : sans lui, la détection ne se lance que sur demande (bouton / API / ligne de commande) et les alertes par
e-mail ne partent jamais d'elles-mêmes. Ce petit service fait tourner l'analyse de chaque mode de DETECTION_MODES
toutes les DETECTION_INTERVAL_MINUTES minutes.

Robustesse : une analyse en échec (base indisponible, par exemple) est journalisée puis réessayée au tour suivant ;
le service ne s'arrête jamais de lui-même. Il s'arrête proprement sur SIGTERM (docker stop).

Lancement manuel :  python -m app.ml.scheduler
"""
import logging
import signal
import threading

from ..core.config import get_settings
from ..core.domain import ALL_FLOWS
from ..core.logging import configure_logging
from .detector import run

log = logging.getLogger("supervision.scheduler")


def main():
    settings = get_settings()
    configure_logging(settings.log_level)
    modes = settings.detection_modes
    if not modes:
        raise SystemExit("DETECTION_MODES ne contient aucun mode valide : rien à planifier.")

    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())     # arrêt propre : on termine l'analyse en cours puis on sort

    interval = settings.detection_interval_minutes * 60
    log.info("Planificateur démarré : modes %s toutes les %d min (Isolation Forest : %s).",
             ", ".join(modes), settings.detection_interval_minutes, "oui" if settings.detection_use_ml else "non")
    while not stop.is_set():
        for mode in modes:
            try:
                run(mode, ALL_FLOWS, reset=False, dry_run=False, use_ml=settings.detection_use_ml)
            except Exception:                         # noqa: BLE001 : le service doit survivre à toute panne ponctuelle
                log.exception("analyse du mode %s en échec ; nouvelle tentative au prochain cycle", mode)
        stop.wait(interval)
    log.info("Planificateur arrêté.")


if __name__ == "__main__":
    main()
