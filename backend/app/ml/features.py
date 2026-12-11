"""
features.py : construit les « vecteurs de caractéristiques » (une ligne = un run ou un export) pour l'Isolation Forest.

Un modèle d'apprentissage ne lit pas des événements : il lit des tableaux de nombres. Ce module fait cette traduction.

Deux profils, choisis selon le type de flux :
  - « transfert » (RF) : un run = une exécution du script, décrite par 6 mesures
      taux d'échec, durée du run, nombre de fichiers, durée médiane d'une tentative,
      maximum de tentatives pour un fichier, tentatives par fichier.
  - « export » (flux SSIS) : un export = un fichier CSV envoyé, décrit par 4 mesures
      volume (lignes), taille, écart au volume habituel DU MÊME CRÉNEAU HORAIRE,
      variation par rapport à l'export précédent du même flux.
    Le volume d'un export SSIS croît au fil de la journée (il contient tout ce que le portail n'a pas encore
    acquitté) : on le compare donc à son créneau, jamais à la moyenne de la journée.

Les valeurs à longue traîne (volumes, durées) passent par ln(1 + x) : un export de 244 000 lignes reste
« très grand » sans écraser toutes les autres échelles.

Ce module ne fait que LIRE la base.
"""
import math
from dataclasses import dataclass
from statistics import median

from .db import TIMEZONE

MIN_TENTATIVES_RUN = 50      # même seuil que zscore.py : un run de 3 tentatives ne se juge pas
RF_FLOWS = ("RF", "OA_PDF")   # documents transférés un par un : profil « transfert »
MIN_PAR_CRENEAU_JOUR = 8     # exports minimum pour une médiane (heure + jour de la semaine)
MIN_PAR_CRENEAU = 5          # exports minimum pour une médiane (heure seule)

FEATURE_LABELS = {
    "taux_echec": "taux d'échec",
    "log_duree_run": "durée du run",
    "log_fichiers": "nombre de fichiers",
    "mediane_tentative_s": "durée médiane des tentatives",
    "log_max_tentatives": "maximum de tentatives",
    "tentatives_par_fichier": "tentatives par fichier",
    "log_lignes": "volume (lignes)",
    "log_taille": "taille du fichier",
    "ecart_creneau": "écart au volume habituel du créneau",
    "variation_precedent": "variation vs export précédent",
}


@dataclass
class Sample:
    """Une observation : identifiants pour retrouver l'événement + valeurs des mesures."""
    run_id: str
    event_id: str
    when: object
    names: tuple
    values: tuple
    info: dict


def profile_for(flow):
    """Profil de mesures d'un flux : « transfert » pour les documents RF et OA, « export » pour les flux SSIS."""
    return "transfert" if flow in RF_FLOWS else "export"


def ln1p(x):
    return math.log1p(max(float(x), 0.0))


def robust_z(value, column):
    """Écart à la médiane en unités de MAD robuste (1,4826 x MAD). Sert à EXPLIQUER un score : quelle mesure dévie ?"""
    med = median(column)
    mad = median([abs(v - med) for v in column]) * 1.4826
    if mad == 0:
        mean = sum(column) / len(column)
        sd = (sum((v - mean) ** 2 for v in column) / max(len(column) - 1, 1)) ** 0.5
        if sd == 0:
            return 0.0
        return (value - mean) / sd
    return (value - med) / mad


def load_transfer_samples(cur, mode, flow):
    """Observations du profil « transfert » : une par run RF ayant au moins MIN_TENTATIVES_RUN tentatives."""
    cur.execute(
        """
        WITH att AS (
            SELECT run_id,
                   COUNT(*) AS n_att,
                   COUNT(*) FILTER (WHERE status = %(echec)s) AS n_fail,
                   PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY attempt_duration_ms) AS med_ms,
                   MAX(attempt) AS max_att,
                   COUNT(DISTINCT file_name) AS n_files
            FROM v_file_attempts
            WHERE mode = %(mode)s AND flow = %(flow)s
            GROUP BY run_id
            HAVING COUNT(*) >= %(min_n)s
        )
        SELECT a.run_id, e.event_id, e.event_ts, e.total_duration_ms, e.files_total,
               a.n_att, a.n_fail, a.med_ms, a.max_att, a.n_files
        FROM att a
        JOIN transfer_events e
          ON e.run_id = a.run_id AND e.event_type = %(fin)s AND e.mode = %(mode)s AND e.flow = %(flow)s
        WHERE e.total_duration_ms IS NOT NULL
        ORDER BY e.event_ts
        """,
        {"mode": mode, "flow": flow, "min_n": MIN_TENTATIVES_RUN, "echec": "echec", "fin": "run_end"},
    )
    names = ("taux_echec", "log_duree_run", "log_fichiers", "mediane_tentative_s",
             "log_max_tentatives", "tentatives_par_fichier")
    out = []
    for r in cur.fetchall():
        n_att = int(r["n_att"])
        vals = (
            100.0 * int(r["n_fail"]) / n_att,
            ln1p(float(r["total_duration_ms"]) / 60000.0),
            ln1p(r["files_total"] or 0),
            float(r["med_ms"] or 0) / 1000.0,
            ln1p(r["max_att"] or 0),
            n_att / max(int(r["n_files"] or 0), 1),
        )
        out.append(Sample(str(r["run_id"]), str(r["event_id"]), r["event_ts"], names, vals,
                          {"tentatives": n_att, "duree_min": round(float(r["total_duration_ms"]) / 60000.0, 1),
                           "fichiers": int(r["files_total"] or 0)}))
    return out


def load_export_samples(cur, mode, flow):
    """Observations du profil « export » : une par fichier CSV exporté avec succès."""
    cur.execute(
        """
        SELECT event_id, run_id, event_ts, file_name, file_size,
               (raw->>%(cle)s)::numeric AS rows,
               EXTRACT(HOUR FROM event_ts AT TIME ZONE %(tz)s)::int AS hour_local,
               EXTRACT(ISODOW FROM event_ts AT TIME ZONE %(tz)s)::int AS dow_local
        FROM transfer_events
        WHERE event_type = %(typ)s AND mode = %(mode)s AND flow = %(flow)s
          AND status = %(ok)s
        ORDER BY event_ts
        """,
        {"mode": mode, "flow": flow, "tz": TIMEZONE, "cle": "rows", "typ": "file_attempt", "ok": "succes"},
    )
    rows = cur.fetchall()
    if not rows:
        return []
    use_rows = any(r["rows"] is not None for r in rows)
    x = [ln1p(r["rows"] if (use_rows and r["rows"] is not None) else (r["file_size"] or 0)) for r in rows]
    # Volume habituel = médiane des exports du même flux, au même créneau horaire ET le même jour de la semaine
    # (les week-ends produisent naturellement moins de factures). Repli : même heure, puis médiane globale.
    by_hd, by_h = {}, {}
    for r, v in zip(rows, x):
        by_hd.setdefault((r["hour_local"], r["dow_local"]), []).append(v)
        by_h.setdefault(r["hour_local"], []).append(v)
    global_med = median(x)

    def baseline(h, d):
        if len(by_hd.get((h, d), ())) >= MIN_PAR_CRENEAU_JOUR:
            return median(by_hd[(h, d)])
        if len(by_h.get(h, ())) >= MIN_PAR_CRENEAU:
            return median(by_h[h])
        return global_med

    names = ("log_lignes", "log_taille", "ecart_creneau", "variation_precedent")
    out, prev = [], None
    for r, v in zip(rows, x):
        base = baseline(r["hour_local"], r["dow_local"])
        vals = (v, ln1p(r["file_size"] or 0), v - base, 0.0 if prev is None else v - prev)
        prev = v
        out.append(Sample(str(r["run_id"]), str(r["event_id"]), r["event_ts"], names, vals,
                          {"fichier": r["file_name"], "lignes": None if r["rows"] is None else int(r["rows"]),
                           "taille": int(r["file_size"] or 0), "heure_locale": r["hour_local"],
                           "jour_iso": r["dow_local"], "mediane_creneau_lignes": round(math.expm1(base))}))
    return out


def load_samples(cur, mode, flow):
    """Point d'entrée : choisit le bon profil selon le flux et retourne la liste des observations."""
    return load_transfer_samples(cur, mode, flow) if profile_for(flow) == "transfert" \
        else load_export_samples(cur, mode, flow)
