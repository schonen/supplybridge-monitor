"""
detector.py : chef d'orchestre de la détection d'anomalies.

Pour chaque flux d'un mode donné, il enchaîne TROIS approches complémentaires :

  1. Règles métier (rules.py)        seuils fixes, faciles à expliquer (ex. « 11 tentatives pour un même fichier »)
  2. Z-score (zscore.py)             écart statistique à la normale du flux (ex. « durée 4 fois l'écart-type »)
  3. Isolation Forest (isolation_forest.py)
                                     modèle d'apprentissage automatique : repère les COMBINAISONS rares de mesures,
                                     sans seuil écrit à la main

Puis il enregistre les anomalies en base (sans doublon), trace l'exécution dans `ml_runs` et, après validation de la
transaction, délègue l'envoi des alertes e-mail à alert_dispatcher (boîte d'envoi).

Utilisation en ligne de commande (depuis le dossier backend) :
    python -m app.ml.detector --mode Production --flow ALL
    python -m app.ml.detector --mode Synthetique --flow RF --dry-run     # compte sans rien écrire
    python -m app.ml.detector --mode Production --no-ml                  # sans Isolation Forest

Appelé aussi par l'API (POST /api/v1/detection/run) et par le planificateur (app.ml.scheduler).
"""
import argparse
import logging
import sys
import time
from collections import Counter
from dataclasses import dataclass, field

from ..core.config import get_settings
from ..core.logging import configure_logging
from ..services.alert_dispatcher import dispatch_pending_alerts
from . import isolation_forest, rules, zscore
from .db import (ALL_FLOWS, DEFAULT_FLOW, FLOWS, MODES, flows_in_mode, get_connection, log_detection_run,
                 reset_anomalies, save_anomalies)

log = logging.getLogger("supervision.detector")


@dataclass
class FlowResult:
    """Bilan de l'analyse d'un flux."""
    found: int = 0                                  # anomalies détectées (toutes, y compris déjà connues)
    inserted: list = field(default_factory=list)    # anomalies nouvelles, réellement enregistrées


def analyse_flow(cur, mode, flow, reset, dry_run, use_ml=True):
    """Analyse un couple (mode, flux) et retourne un FlowResult."""
    started = time.perf_counter()
    cur.execute("SELECT COUNT(*) AS n FROM transfer_events WHERE mode = %s AND flow = %s", (mode, flow))
    n_events = cur.fetchone()["n"]
    log.info("##### Mode %s | flux %s : %d événements en base", mode, flow, n_events)
    if n_events == 0:
        log.info("Aucun événement pour ce couple : rien à analyser.")
        return FlowResult()

    # --- Les trois détecteurs, du plus lisible au plus « boîte noire » ---
    log.info("1. Règles métier applicables : %s", ", ".join(rules.rules_for_flow(flow)))
    found_rules = rules.detect_all(cur, mode, flow)
    log.info("2. Z-score...")
    found_z = zscore.detect_all(cur, mode, flow)
    found_ml = []
    if use_ml:
        log.info("3. Isolation Forest...")
        found_ml = isolation_forest.detect_all(cur, mode, flow)
    found = found_rules + found_z + found_ml

    log.info("=== Anomalies détectées ===")
    counts = Counter((a.anomaly_type, a.rule_name, a.severity) for a in found)
    for (kind, rule, severity), n in sorted(counts.items()):
        log.info("  %-17s %-26s %-9s %5d", kind, rule, severity, n)
    log.info("  TOTAL : %d (règles : %d, z-score : %d, isolation forest : %d)",
             len(found), len(found_rules), len(found_z), len(found_ml))

    if dry_run:
        return FlowResult(found=len(found))

    if reset:
        log.info("%d anomalies non résolues supprimées (%s/%s).", reset_anomalies(cur, mode, flow), mode, flow)
    inserted = save_anomalies(cur, found)
    log.info("%d anomalies insérées, %d déjà présentes (ignorées).", len(inserted), len(found) - len(inserted))

    params = {"ml": use_ml,
              "ml_score_min": isolation_forest.SCORE_MIN or isolation_forest.SCORE_MIN_PAR_PROFIL,
              "ml_max_fraction": isolation_forest.MAX_FRACTION, "reset": reset}
    log_detection_run(cur, mode, flow, n_events, len(found_rules), len(found_z), len(found_ml), len(inserted),
                      int((time.perf_counter() - started) * 1000), params)
    return FlowResult(found=len(found), inserted=inserted)


def run(mode, flow, reset=False, dry_run=False, use_ml=True):
    """
    Lance l'analyse. Retourne 0 si tout s'est bien passé, 1 s'il n'y avait rien à analyser.
    Les écritures sont validées en une seule transaction : tout ou rien.
    """
    conn = get_connection()
    try:
        with conn.cursor() as cur:
            flows = flows_in_mode(cur, mode) if flow == ALL_FLOWS else [flow]
            if not flows:
                log.info("Aucun événement pour le mode %s : rien à analyser.", mode)
                return 1
            total = 0
            for f in flows:
                result = analyse_flow(cur, mode, f, reset, dry_run, use_ml)
                total += result.found
            if dry_run:
                conn.rollback()
                log.info("Dry-run : rien n'a été écrit en base.")
            else:
                conn.commit()
            log.info("Bilan : %d anomalies détectées sur %d flux.", total, len(flows))
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()

    # L'e-mail part APRÈS la validation en base. Après un --reset, les anomalies recréées sont déjà connues des
    # opérateurs : on les marque traitées sans rien envoyer (send=False).
    if not dry_run:
        dispatch_pending_alerts(mode, send=not reset)
    return 0


def main():
    ap = argparse.ArgumentParser(description="Détection d'anomalies (règles métier + z-score + Isolation Forest)")
    ap.add_argument("--mode", required=True, choices=MODES, help="Mode à analyser")
    ap.add_argument("--flow", default=DEFAULT_FLOW, choices=FLOWS + (ALL_FLOWS,),
                    help=f"Flux à analyser (défaut {DEFAULT_FLOW}) ou {ALL_FLOWS}")
    ap.add_argument("--reset", action="store_true",
                    help="Supprime d'abord les anomalies non résolues du couple (mode, flux)")
    ap.add_argument("--dry-run", action="store_true", help="Compte sans rien écrire")
    ap.add_argument("--no-ml", action="store_true", help="Désactive l'Isolation Forest (règles + z-score seuls)")
    ap.add_argument("--ml-score-min", type=float, default=None,
                    help=f"score minimal de l'Isolation Forest (défaut par profil : {isolation_forest.SCORE_MIN_PAR_PROFIL})")
    ap.add_argument("--ml-max-fraction", type=float, default=None,
                    help=f"part maximale d'observations signalées (défaut {isolation_forest.MAX_FRACTION})")
    args = ap.parse_args()
    configure_logging(get_settings().log_level, plain=True)
    if args.ml_score_min is not None:
        isolation_forest.SCORE_MIN = args.ml_score_min
    if args.ml_max_fraction is not None:
        isolation_forest.MAX_FRACTION = args.ml_max_fraction
    sys.exit(run(args.mode, args.flow, reset=args.reset, dry_run=args.dry_run, use_ml=not args.no_ml))


if __name__ == "__main__":
    main()