"""logging.py : configuration unique de la journalisation (API, détecteur, planificateur)."""
import logging
import sys

_FORMAT = "%(asctime)s %(levelname)-7s %(name)s : %(message)s"


def configure_logging(level="INFO", *, plain=False):
    """
    Configure le logger racine, une seule fois, avec sortie standard (adaptée à Docker : `docker logs`).

    plain=True supprime l'horodatage et le niveau : utilisé par les commandes en ligne (`python -m app.ml.detector`)
    dont la sortie est lue par un humain comme un rapport.
    """
    root = logging.getLogger()
    for handler in list(root.handlers):          # évite les doublons si la fonction est appelée deux fois
        root.removeHandler(handler)
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(logging.Formatter("%(message)s" if plain else _FORMAT))
    root.addHandler(handler)
    root.setLevel(getattr(logging, str(level).upper(), logging.INFO))
    # uvicorn gère déjà ses propres journaux d'accès ; on évite qu'ils soient dupliqués par le logger racine
    logging.getLogger("uvicorn.access").propagate = False
