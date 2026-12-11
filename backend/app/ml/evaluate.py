"""
evaluate.py : mesure la qualité du détecteur en comparant ses anomalies à la « vérité terrain » du générateur.

Le générateur de données fictives (scripts/historique/make_fake_log.py) injecte des anomalies connues et note, pour
chaque run, ce qu'il a injecté. Ce module vérifie si le détecteur les a retrouvées.

Une détection compte comme vrai positif UNIQUEMENT si une règle ATTENDUE pour l'étiquette s'est déclenchée (un signal
sans rapport avec l'anomalie injectée n'est pas un succès). Toute anomalie sur un run « normal » est un faux positif.
Les runs « consequence_interruption » sont ignorés.

Résultat : rappel (part des anomalies injectées retrouvées) et précision (part des alertes justifiées).

Utilisation (depuis le dossier backend, accès base configuré par DB_*) :
    python -m app.ml.evaluate --mode Synthetique --truth ../data/historique-test/verite_terrain.csv
    ... --min-severity medium     # ignore les anomalies de gravité « low »
    ... --flow RF                 # flux évalué (défaut RF : la vérité terrain ne concerne que RF)
"""
import argparse
import csv
from collections import Counter, defaultdict

from .db import DEFAULT_FLOW, FLOWS, MODES, TIMEZONE, get_connection

SEV = {"low": 0, "medium": 1, "high": 2, "critical": 3}
TOLERES = {"consequence_interruption"}
EXPECTED = {
    "degradation": {"zscore_taux_echec_run", "degradation_nocturne", "zscore_duree_run"},
    "lenteur": {"zscore_duree_mediane_run", "zscore_duree_run"},
    "rafale": {"retry_excessif"},
    "interruption": {"run_incomplet"},
    "volume_bas": {"volume_bas"},
}


def load_truth(path):
    with open(path, newline="", encoding="utf-8-sig") as f:
        rows = list(csv.DictReader(f))
    for i in range(len(rows) - 1):
        if rows[i]["label"] == "interruption" and rows[i + 1]["label"] == "normal":
            rows[i + 1]["label"] = "consequence_interruption"
    return {r["run_start"][:16]: r["label"] for r in rows}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=MODES)
    ap.add_argument("--flow", default=DEFAULT_FLOW, choices=FLOWS)
    ap.add_argument("--truth", required=True)
    ap.add_argument("--min-severity", default="low", choices=list(SEV))
    ap.add_argument("--only", default="", help="ne retenir que les regles dont le nom commence par ce prefixe "
                    "(ex. isolation_forest : mesure l'Isolation Forest SEUL, sans les regles ni le z-score)")
    args = ap.parse_args()
    truth = load_truth(args.truth)
    floor = SEV[args.min_severity]

    conn = get_connection()
    with conn.cursor() as cur:
        cur.execute(
            "SELECT run_id, event_ts AT TIME ZONE %s AS local_ts FROM transfer_events "
            "WHERE event_type = 'run_start' AND mode = %s AND flow = %s", (TIMEZONE, args.mode, args.flow))
        runs = {r["local_ts"].strftime("%Y-%m-%d %H:%M"): str(r["run_id"]) for r in cur.fetchall()}
        cur.execute("SELECT run_id, rule_name, severity FROM anomalies WHERE mode = %s AND flow = %s",
                    (args.mode, args.flow))
        hits = defaultdict(set)
        for r in cur.fetchall():
            if SEV[r["severity"]] >= floor and r["rule_name"].startswith(args.only):
                hits[str(r["run_id"])].add(r["rule_name"])
    conn.close()

    per = defaultdict(lambda: {"runs": 0, "any": 0, "target": 0, "rules": Counter()})
    tp = fp = fn = missing = 0
    for key, label in truth.items():
        rid = runs.get(key)
        if rid is None:
            missing += 1
            continue
        h = hits.get(rid, set())
        s = per[label]
        s["runs"] += 1
        s["any"] += bool(h)
        s["rules"].update(h)
        if label in TOLERES:
            continue
        if label == "normal":
            fp += bool(h)
        else:
            expected = EXPECTED.get(label, set())
            if args.only.startswith("isolation_forest"):
                expected = {"isolation_forest_run"}       # l'Isolation Forest n'est pas cense connaitre l'etiquette
            on_target = bool(h & expected)
            s["target"] += on_target
            tp, fn = (tp + 1, fn) if on_target else (tp, fn + 1)

    print(f"Flux {args.flow} | gravite minimale : {args.min_severity}")
    print(f"{'etiquette':<26}{'runs':>5}{'signal':>8}{'bonne regle':>13}  regles (nb de runs)")
    for label, s in sorted(per.items()):
        rules = ", ".join(f"{k}={v}" for k, v in s["rules"].most_common())
        print(f"{label:<26}{s['runs']:>5}{s['any']:>8}{s['target']:>13}  {rules}")
    if missing:
        print(f"\n{missing} run(s) de la verite introuvables en base (mauvais mode/flux ou autre tirage).")
    print(f"\nVrais positifs {tp} | faux negatifs {fn} | faux positifs {fp}")
    print(f"Rappel    : {100 * tp / max(tp + fn, 1):.0f} %")
    print(f"Precision : {100 * tp / max(tp + fp, 1):.0f} %")


if __name__ == "__main__":
    main()
