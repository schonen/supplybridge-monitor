"""
zscore.py : détection statistique par z-score.

Principe, sans jargon : on mesure de combien d'« écarts-types » une valeur s'éloigne de la moyenne de son flux.

    z = (valeur - moyenne) / écart-type

Un z de 0 = valeur ordinaire ; z = 3 = valeur très rare (moins de 1 cas sur 100 si les données suivent une loi normale).

Grandeurs surveillées (une anomalie par RUN, pas par tentative : cela évite l'avalanche d'alertes) :
  - taux d'échec d'un run
  - durée d'un run non vide (les runs vides de 12:00 sont exclus : ils sont courts par nature)
  - durée MÉDIANE des tentatives d'un run (la médiane ignore les tentatives isolées anormalement lentes)

Multi-flux : la moyenne et l'écart-type sont calculés UNE fois par couple (mode, flux). Le z-score s'auto-calibre
donc sur chaque flux, dès que l'échantillon est suffisant (MIN_ECHANTILLON). Un flux trop jeune est simplement
ignoré, avec un message dans le journal.

Seuls les écarts vers le HAUT sont signalés (un run anormalement rapide n'est pas un incident).

Limites connues : une moyenne globale ne suit pas une dérive lente (à traiter plus tard par fenêtre glissante) et un
run très anormal gonfle l'écart-type (effet de masque).
"""
import logging
from statistics import fmean, stdev

from .db import Anomaly, run_end_event_ids

log = logging.getLogger("supervision.zscore")

Z_RUN = 2.5            # seuil de déclenchement ; abaissé car on dispose de peu de runs (~45)
MIN_ECHANTILLON = 30   # en dessous, la moyenne et l'écart-type ne sont pas fiables
MIN_TENTATIVES_RUN = 50  # un run de quelques tentatives ne se juge pas (même seuil que rules.py et features.py)


def mean_std(values):
    """(moyenne, écart-type) ou None si l'échantillon est trop petit ou sans variation (division par zéro évitée)."""
    if len(values) < MIN_ECHANTILLON:
        return None
    sd = stdev(values)
    if sd == 0:
        return None
    return fmean(values), sd


def zscore(x, mean, sd):
    """Nombre d'écarts-types entre la valeur x et la moyenne."""
    return (x - mean) / sd


def severity_from_z(z):
    """Gravité selon l'ampleur de l'écart : >= 5 critique, >= 4 haute, >= 3 moyenne, sinon basse."""
    z = abs(z)
    if z >= 5:
        return "critical"
    if z >= 4:
        return "high"
    if z >= 3:
        return "medium"
    return "low"


def detect_run_failure_rate(cur, mode, flow, ends):
    """Compare le taux d'échec de chaque run au taux d'échec habituel du flux."""
    cur.execute(
        """
        SELECT run_id, COUNT(*) AS total,
               COUNT(*) FILTER (WHERE status = 'echec') AS echecs
        FROM v_file_attempts
        WHERE mode = %s AND flow = %s
        GROUP BY run_id
        HAVING COUNT(*) >= %s
        """,
        (mode, flow, MIN_TENTATIVES_RUN),
    )
    rows = cur.fetchall()
    taux = [100.0 * r["echecs"] / r["total"] for r in rows]
    st = mean_std(taux)
    if st is None:
        log.info("  [zscore] %s : taux d'échec par run : échantillon insuffisant ou sans variation (%d runs)", flow, len(rows))
        return []
    m, sd = st
    out = []
    for r, t in zip(rows, taux):
        z = zscore(t, m, sd)
        if z > Z_RUN:
            rid = str(r["run_id"])
            out.append(Anomaly(
                anomaly_type="zscore", rule_name="zscore_taux_echec_run",
                severity=severity_from_z(z), score=z,
                description=f"Taux d'échec du run : {t:.1f}% (moyenne {m:.1f}%, z={z:.2f})",
                mode=mode, flow=flow, run_id=rid, event_id=ends.get(rid),
                details={"taux_pct": round(t, 2), "moyenne_pct": round(m, 2),
                         "ecart_type": round(sd, 2), "total": int(r["total"]),
                         "echecs": int(r["echecs"]), "seuil_z": Z_RUN},
            ))
    return out


def detect_run_duration(cur, mode, flow):
    cur.execute(
        """
        SELECT event_id, run_id, total_duration_ms
        FROM transfer_events
        WHERE event_type = 'run_end' AND mode = %s AND flow = %s
          AND COALESCE(files_ok, 0) > 0
          AND total_duration_ms IS NOT NULL
        """,
        (mode, flow),
    )
    rows = cur.fetchall()
    durees = [float(r["total_duration_ms"]) for r in rows]
    st = mean_std(durees)
    if st is None:
        log.info("  [zscore] %s : durée des runs : échantillon insuffisant ou sans variation (%d runs non vides)", flow, len(rows))
        return []
    m, sd = st
    out = []
    for r, d in zip(rows, durees):
        z = zscore(d, m, sd)
        if z > Z_RUN:
            out.append(Anomaly(
                anomaly_type="zscore", rule_name="zscore_duree_run",
                severity=severity_from_z(z), score=z,
                description=(f"Durée du run : {d / 60000:.1f} min "
                             f"(moyenne {m / 60000:.1f} min, z={z:.2f})"),
                mode=mode, flow=flow, run_id=str(r["run_id"]), event_id=str(r["event_id"]),
                details={"duree_ms": int(d), "moyenne_ms": round(m), "ecart_type_ms": round(sd),
                         "seuil_z": Z_RUN},
            ))
    return out


def detect_run_attempt_speed(cur, mode, flow, ends):
    """Durée MÉDIANE des tentatives de chaque run, comparée à celle des autres runs du même flux."""
    cur.execute(
        """
        SELECT run_id, COUNT(*) AS n,
               PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY attempt_duration_ms) AS med_ms
        FROM v_file_attempts
        WHERE mode = %s AND flow = %s AND attempt_duration_ms IS NOT NULL
        GROUP BY run_id
        HAVING COUNT(*) >= %s
        """,
        (mode, flow, MIN_TENTATIVES_RUN),
    )
    rows = cur.fetchall()
    meds = [float(r["med_ms"]) for r in rows]
    st = mean_std(meds)
    if st is None:
        log.info("  [zscore] %s : durée médiane des tentatives : échantillon insuffisant ou sans variation (%d runs)", flow, len(rows))
        return []
    m, sd = st
    out = []
    for r, d in zip(rows, meds):
        z = zscore(d, m, sd)
        if z > Z_RUN:
            rid = str(r["run_id"])
            out.append(Anomaly(
                anomaly_type="zscore", rule_name="zscore_duree_mediane_run",
                severity=severity_from_z(z), score=z,
                description=(f"Tentatives lentes : médiane {d / 1000:.1f} s "
                             f"(moyenne des runs {m / 1000:.1f} s, z={z:.2f})"),
                mode=mode, flow=flow, run_id=rid, event_id=ends.get(rid),
                details={"mediane_ms": round(d), "moyenne_ms": round(m),
                         "ecart_type_ms": round(sd), "tentatives": int(r["n"]), "seuil_z": Z_RUN},
            ))
    return out


def detect_all(cur, mode, flow):
    """Lance les trois contrôles statistiques sur un couple (mode, flux)."""
    # `ends` : pour dater une anomalie de niveau run, on la rattache à l'événement de fin de ce run.
    ends = run_end_event_ids(cur, mode, flow)
    return (detect_run_failure_rate(cur, mode, flow, ends)
            + detect_run_duration(cur, mode, flow)
            + detect_run_attempt_speed(cur, mode, flow, ends))
