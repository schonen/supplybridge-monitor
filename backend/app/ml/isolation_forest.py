"""
isolation_forest.py : detection multivariee par Isolation Forest.

Principe (sans jargon) : on construit beaucoup d'arbres de decision ALEATOIRES qui coupent les donnees au hasard.
Un point "normal" est noye dans la foule : il faut beaucoup de coupures pour l'isoler. Un point inhabituel est
isole en quelques coupures seulement. Le score (0 a 1) mesure cette facilite d'isolement : plus il est proche de 1,
plus l'observation est rare, PAR RAPPORT AUX AUTRES OBSERVATIONS DU MEME FLUX.

Ce que l'Isolation Forest apporte par rapport aux regles et au z-score :
  - il regarde PLUSIEURS mesures a la fois (un run peut avoir chacune de ses mesures acceptable, et une
    combinaison pourtant inhabituelle) ;
  - il n'exige aucun seuil ecrit a la main ;
  - il s'adapte a chaque flux : un modele par flux, jamais de melange.
Limites : il dit QUE c'est inhabituel, pas POURQUOI (d'ou l'explication ajoutee ci-dessous) ; avec peu de donnees
ou des anomalies frequentes, il devient peu fiable (d'ou MIN_ECHANTILLON et MAX_FRACTION).

Parametres a calibrer sur l'historique reel. Le modele est recalcule a chaque execution (donnees petites : < 1 s).
"""
import logging

from .db import Anomaly
from .features import FEATURE_LABELS, load_samples, profile_for, robust_z

log = logging.getLogger("supervision.isolation_forest")

MIN_ECHANTILLON = 40      # en dessous, les arbres n'ont pas assez de matière
FIABLE_A_PARTIR_DE = 100  # sous ce nombre d'observations le resultat est indique "fiabilite limitee"
N_ARBRES = 300
GRAINE = 42               # resultat reproductible
# Score minimal pour signaler (~0,4 = normal). Un seuil PAR PROFIL, car l'echelle des scores depend du nombre de mesures :
#   export    : 0,62 calibre sur les 3 285 exports SSIS REELS ;
#   transfert : 0,55 PROVISOIRE, calibre sur du RF synthetique seulement (a recalibrer sur l'historique RF reel).
SCORE_MIN_PAR_PROFIL = {"export": 0.62, "transfert": 0.55}
SCORE_MIN = None          # si renseigne (option --ml-score-min), remplace le seuil du profil
MAX_FRACTION = 0.05       # on ne signale jamais plus de 5 % des observations
SEUILS_GRAVITE = ((0.74, "critical"), (0.70, "high"), (0.66, "medium"))   # sinon "low"


def severity_from_score(score):
    """Gravité selon le score 0..1 : plus il approche 1, plus l'observation est rare (seuils dans SEUILS_GRAVITE)."""
    for seuil, sev in SEUILS_GRAVITE:
        if score >= seuil:
            return sev
    return "low"


def score_samples(matrix):
    """Score d'anomalie (0 a 1, plus haut = plus rare) pour chaque ligne de la matrice."""
    # Imports tardifs : numpy / scikit-learn sont lourds et inutiles tant qu'on ne lance pas le modèle.
    import numpy as np
    from sklearn.ensemble import IsolationForest
    X = np.asarray(matrix, dtype=float)
    model = IsolationForest(n_estimators=N_ARBRES, max_samples=min(256, len(X)),
                            contamination="auto", random_state=GRAINE)
    model.fit(X)
    # scikit-learn renvoie des scores négatifs (plus bas = plus anormal) ; on inverse le signe pour lire
    # « plus haut = plus rare », comme dans toute la documentation du projet.
    return (-model.score_samples(X)).tolist()


def score_min_for(profile):
    return SCORE_MIN if SCORE_MIN is not None else SCORE_MIN_PAR_PROFIL[profile]


def select_anomalies(scores, score_min, max_fraction=None):
    """Indices retenus : score >= score_min, au plus max_fraction des observations (les plus hauts d'abord)."""
    max_fraction = MAX_FRACTION if max_fraction is None else max_fraction
    # On classe du plus rare au moins rare, puis on garde au plus `cap` observations : le détecteur ne
    # « crie » jamais sur plus de MAX_FRACTION des données, même si le modèle est mal calibré.
    order = sorted(range(len(scores)), key=lambda i: -scores[i])
    cap = max(1, int(len(scores) * max_fraction))
    return [i for i in order[:cap] if scores[i] >= score_min]


def explain(sample, columns, top=2):
    """Les mesures qui s'ecartent le plus de la normale (z robuste), de la plus forte a la plus faible."""
    zs = []
    for j, name in enumerate(sample.names):
        zs.append((name, robust_z(sample.values[j], columns[j]), sample.values[j]))
    zs.sort(key=lambda t: -abs(t[1]))
    return [{"mesure": n, "libelle": FEATURE_LABELS.get(n, n), "z_robuste": round(z, 1), "valeur": round(v, 3)}
            for n, z, v in zs[:top]]


def describe(top):
    parts = [f"{t['libelle']} ({'+' if t['z_robuste'] >= 0 else ''}{t['z_robuste']})" for t in top]
    return "Combinaison rare : " + ", ".join(parts)


def detect_all(cur, mode, flow):
    """Entraîne un modèle sur les observations du flux et retourne les anomalies retenues."""
    # 1. Transformer les événements en « observations » chiffrées (une ligne = un run ou un export), voir features.py
    samples = load_samples(cur, mode, flow)
    if len(samples) < MIN_ECHANTILLON:
        log.info("  [isolation forest] %s : échantillon insuffisant (%d observations, minimum %d)",
                 flow, len(samples), MIN_ECHANTILLON)
        return []
    # 2. Entraîner le modèle sur ces observations et noter chacune (score 0..1)
    matrix = [s.values for s in samples]
    scores = score_samples(matrix)
    columns = [[row[j] for row in matrix] for j in range(len(matrix[0]))]
    profile = profile_for(flow)
    rule = "isolation_forest_run" if profile == "transfert" else "isolation_forest_export"
    ranks = {i: k + 1 for k, i in enumerate(sorted(range(len(scores)), key=lambda i: -scores[i]))}
    out = []
    seuil = score_min_for(profile)
    # 3. Ne retenir que les observations assez rares, et EXPLIQUER chacune (quelles mesures s'écartent le plus)
    for i in select_anomalies(scores, seuil):
        s = samples[i]
        top = explain(s, columns)
        out.append(Anomaly(
            anomaly_type="isolation_forest", rule_name=rule, severity=severity_from_score(scores[i]),
            score=scores[i], description=describe(top), mode=mode, flow=flow,
            run_id=s.run_id, event_id=s.event_id,
            details={"profil": profile, "rang": ranks[i], "observations": len(samples),
                     "score_min": seuil, "fraction_max": MAX_FRACTION, "arbres": N_ARBRES,
                     "fiabilite": "limitee" if len(samples) < FIABLE_A_PARTIR_DE else "normale",
                     "mesures": {n: round(v, 3) for n, v in zip(s.names, s.values)},
                     "plus_ecartees": top, **s.info},
        ))
    return out
