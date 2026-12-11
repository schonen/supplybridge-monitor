#!/usr/bin/env python3
"""
make_fake_log.py : genere un journal Transfert-RF FICTIF, au meme format que le vrai,
et un fichier "verite terrain" qui dit, pour chaque run, s'il est normal ou quelle anomalie
y a ete injectee.

A quoi ca sert (et a quoi ca ne sert pas)
  - Developper et tester le pipeline (export -> base -> detection) sans toucher aux vrais journaux.
  - Evaluer les detecteurs sur des anomalies DONT ON CONNAIT L'EXISTENCE (verite terrain).
  - Ca ne prouve PAS que les detecteurs marchent sur les vraies donnees : le resultat final
    doit toujours etre confirme sur l'historique reel.

Calibrage (mesure sur le vrai journal) :
  - 52,8 % des tentatives echouent ; 48,1 % des fichiers passent du premier coup
    -> les echecs sont modelises comme des tirages independants (p ~ 0,52) ;
  - ~165 fichiers par jour ; un run a 00:30 traite le dossier de la veille, un run a 12:00 est le plus souvent vide ;
  - ~3 s d'attente apres un echec ; une tentative dure ~6 a 10 s (hypothese de tendance : plus lent avec le temps).

Aucun nom reel : les noms de fichiers et codes fournisseur sont inventes.

Usage :
  python make_fake_log.py --days 45 --seed 7 --out data/historique-test/Transfert-RF-fictif.log \
                          --truth data/historique-test/verite_terrain.csv
"""
import argparse
import csv
import datetime as dt
import os
import random

P_FAIL = 0.52           # probabilite d'echec d'une tentative (valeur mesuree : 0,528)
RETRY_WAIT = 3          # secondes d'attente apres un echec (comme le vrai script)
DEST = "/site/wwwroot/wwwroot/files/rf/"
SRC = r"\\sabcweb101\PF_Ordres_Virements_Fournisseurs\RF" + "\\"
WINSCP = r"C:\Program Files (x86)\WinSCP\WinSCP.exe"
ANOMALIES = ["degradation", "lenteur", "volume_bas", "interruption", "rafale"]


def fmt(t):
    return t.strftime("%Y-%m-%d %H:%M:%S")


class Writer:
    def __init__(self):
        self.lines = []
        self.t = None

    def log(self, level, msg, t=None):
        self.lines.append(f"{fmt(t or self.t)} [{level}] {msg}")


def make_names(rnd, n, day):
    """Noms fictifs de la forme RF_AAMMJJ_Fxxxxx_NNNNNNNNNN[_k].PDF (codes inventes)."""
    names = []
    codes = [f"F{rnd.choice('ABCDEFGHIJKLMNOPQRSTUVWXYZ')}{rnd.randint(1, 600):05d}" for _ in range(max(n // 6, 1))]
    ref = 6710000000 + rnd.randint(0, 999999)
    i = 0
    while len(names) < n:
        code = codes[i % len(codes)]
        for k in range(rnd.randint(1, 6)):
            if len(names) >= n:
                break
            suffix = "" if k == 0 else f"_{k}"
            ext = "TIF" if rnd.random() < 0.01 else "PDF"
            names.append(f"RF_{day:%y%m%d}_{code}_{ref + i}{suffix}.{ext}")
        i += 1
    return names


def simulate(args):
    rnd = random.Random(args.seed)
    start = dt.date.fromisoformat(args.start)
    w = Writer()
    truth = []
    pending = []                 # dossiers pas encore traites : [(date, [noms])]
    already = 90                 # compteur "deja traites"
    run_no = 0
    stats = {"runs": 0, "attempts": 0, "echecs": 0, "succes": 0, "fichiers": 0}

    # Plan des anomalies : environ une toutes les 6 nuits, sur des runs de 00:30
    plan = {}
    for d in range(3, args.days):
        if rnd.random() < 1 / 6:
            plan[d] = rnd.choice(ANOMALIES)
    consequence = {}             # jour -> libelle quand un backlog suit une interruption

    for d in range(args.days):
        day = start + dt.timedelta(days=d)
        # le dossier de la veille est disponible pour le run de 00:30
        if d > 0:
            folder_day = day - dt.timedelta(days=1)
            n = args.files + rnd.choice([0, 0, 0, 1, -1])
            kind = plan.get(d)
            if kind == "volume_bas":
                n = rnd.randint(15, 60)
            pending.append((folder_day, make_names(rnd, n, folder_day)))

        for hh, mm in ((0, 30), (12, 0)):
            run_no += 1
            t = dt.datetime.combine(day, dt.time(hh, mm, rnd.randint(1, 12)))
            kind = plan.get(d) if (hh, mm) == (0, 30) else None
            label = kind or "normal"
            if (hh, mm) == (0, 30) and d in consequence:
                label = consequence[d]
            scale = 0.70 + 0.35 * (d / max(args.days - 1, 1))      # tendance de duree (hypothese)
            p_fail = P_FAIL
            speed = 1.0
            interrupt_at = None
            burst = None
            if kind == "degradation":
                p_fail = 0.85
            elif kind == "lenteur":
                speed = 2.2
            elif kind == "interruption":
                interrupt_at = rnd.uniform(0.25, 0.7)
            elif kind == "rafale":
                burst = [rnd.randint(40, 120), 30]                   # [attempt index, longueur]

            folders = list(pending)
            total = sum(len(f[1]) for f in folders)
            w.t = t
            w.log("INFO", "=" * 40)
            w.log("INFO", "DEBUT DE LA ROUTINE DE TRANSFERT RF")
            w.log("INFO", "=" * 40)
            w.log("INFO", f"WinSCP.exe trouve : {WINSCP}")
            t += dt.timedelta(seconds=1); w.t = t
            w.log("INFO", f"Dossier source accessible : {SRC}")
            w.log("INFO", f"{len(folders)} dossier(s) a traiter (deja traites : {already})")
            t += dt.timedelta(seconds=1); w.t = t
            w.log("INFO", f"Total fichiers a transferer : {total}")
            run_start_ts = fmt(w.t)
            ok_files = 0
            att_index = 0
            interrupted = False
            run_attempts = 0
            run_fail = 0

            for fdate, names in folders:
                w.log("INFO", "-" * 40)
                w.log("INFO", f"DOSSIER : {fdate:%Y-%m-%d}")
                w.log("INFO", f"{len(names)} fichier(s) trouve(s) dans {fdate:%Y-%m-%d}")
                for name in names:
                    if interrupt_at is not None and ok_files >= interrupt_at * total:
                        k = 1
                        w.t = t
                        w.log("INFO", f"Tentative {k} : {name}")
                        interrupted = True
                        break
                    k = 0
                    while True:
                        k += 1
                        att_index += 1
                        w.t = t
                        w.log("INFO", f"Tentative {k} : {name}")
                        in_burst = burst and burst[0] <= att_index < burst[0] + burst[1]
                        fail = in_burst or (rnd.random() < p_fail)
                        if fail:
                            dur = min(max(rnd.gauss(7.8, 2.6), 3.0), 16.0) * scale * speed
                        else:
                            dur = min(max(rnd.gauss(8.6, 1.1), 5.0), 13.0) * scale * speed
                        t = t + dt.timedelta(seconds=max(int(round(dur)), 1))
                        w.t = t
                        run_attempts += 1
                        if fail:
                            run_fail += 1
                            w.log("ERREUR", "WinSCP code retour : 1")
                            w.log("ERREUR", f"Echec tentative {k} : {name}")
                            w.log("ATTENTE", f"Nouvelle tentative dans {RETRY_WAIT} secondes...")
                            t = t + dt.timedelta(seconds=RETRY_WAIT)
                        else:
                            ok_files += 1
                            w.log("SUCCES", f"[{ok_files}/{total}] SUCCES - {name} -> {DEST}")
                            break
                if interrupted:
                    break
                w.t = t
                w.log("SUCCES", f"DOSSIER TERMINE : {fdate:%Y-%m-%d}")
                pending.remove((fdate, names))
                already += 1

            if interrupted:
                # le script est coupe (Ctrl+C) : le bloc finally ecrit la fin, mais pas le bilan
                w.log("INFO", "FIN DE LA ROUTINE AU REVOIR")
                w.log("INFO", "=" * 40)
                # le backlog sera traite par le run suivant : on le marque comme consequence
                nxt = d if (hh, mm) == (0, 30) else d + 1
                if (hh, mm) == (0, 30):
                    pass
                consequence[d + 1] = "consequence_interruption"
            else:
                w.log("INFO", "=" * 40)
                w.log("SUCCES", f"TOUS LES FICHIERS ONT ETE TRAITES : {ok_files}/{total}")
                w.log("SUCCES", "=" * 40)
                w.log("INFO", "FIN DE LA ROUTINE AU REVOIR")
                w.log("INFO", "=" * 40)

            stats["runs"] += 1
            stats["attempts"] += run_attempts
            stats["echecs"] += run_fail
            stats["succes"] += ok_files
            stats["fichiers"] += total
            truth.append({"run_start": run_start_ts, "heure": f"{hh:02d}:{mm:02d}", "label": label,
                          "fichiers": total, "tentatives": run_attempts, "echecs": run_fail,
                          "interrompu": int(interrupted)})
    return w.lines, truth, stats


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--days", type=int, default=45)
    ap.add_argument("--start", default="2026-08-10")
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--files", type=int, default=165, help="fichiers par jour (valeur typique)")
    ap.add_argument("--out", default="data/historique-test/Transfert-RF-fictif.log")
    ap.add_argument("--truth", default="data/historique-test/verite_terrain.csv")
    args = ap.parse_args()

    lines, truth, stats = simulate(args)
    for p in (args.out, args.truth):
        os.makedirs(os.path.dirname(os.path.abspath(p)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    with open(args.truth, "w", encoding="utf-8", newline="") as f:
        wr = csv.DictWriter(f, fieldnames=list(truth[0].keys()))
        wr.writeheader()
        wr.writerows(truth)

    labels = {}
    for r in truth:
        labels[r["label"]] = labels.get(r["label"], 0) + 1
    print(f"Journal : {args.out}  ({len(lines)} lignes)")
    print(f"Verite  : {args.truth}")
    print(f"Runs {stats['runs']} | fichiers {stats['fichiers']} | tentatives {stats['attempts']} "
          f"| echecs {stats['echecs']} ({100 * stats['echecs'] / max(stats['attempts'], 1):.1f} %)")
    print("Etiquettes :", ", ".join(f"{k}={v}" for k, v in sorted(labels.items())))


if __name__ == "__main__":
    main()