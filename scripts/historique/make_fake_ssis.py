#!/usr/bin/env python3
"""
make_fake_ssis.py : genere un jeu d'evenements SSIS FICTIF, au meme contrat que les vrais
exports du package SSIS_Portail_Four, et un fichier "verite terrain" pour evaluer les detecteurs.

A quoi ca sert (et a quoi ca ne sert pas)
  - Developper et tester les dashboards Grafana et l'Isolation Forest sur les flux SSIS
    (FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS) sans avoir acces a l'entreprise.
  - Evaluer les detecteurs sur des anomalies DONT ON CONNAIT L'EXISTENCE (verite terrain).
  - Ca ne prouve PAS que les detecteurs marchent sur les vraies donnees : le resultat final
    doit toujours etre confirme sur les exports reels.

Calibrage (d'apres les observations reelles de l'audit) :
  - Volume typique FACTURES : ~2 300 lignes par export
  - Volume typique OA_HEADS : ~350 lignes par export
  - Volume typique OA_LINES  : ~1 800 lignes par export
  - Volume typique FOURNISSEURS : ~120 lignes
  - Volume typique OPERATEURS   : ~50 lignes
  - 1 export par flux toutes les 6 heures (4 creneaux : 00h, 06h, 12h, 18h)
  - Le volume croit au fil de la journee (accumulation de ce que le portail n'a pas acquitte)

Anomalies injectees (~1 par mois et par flux) :
  - "volume_haut"       : volume x 50 a x 100 (bug d'accumulation)
  - "volume_bas"        : volume / 10 (export tronque)
  - "export_vide"       : 0 ligne en semaine (panne silencieuse)
  - "variation_brutale" : volume x 20 par rapport a l'export precedent
  - "ecart_creneau"     : volume hors norme pour l'heure habituelle

Usage :
    python make_fake_ssis.py --days 90 --seed 42 \
        --out data/historique-test/events-ssis-fictif.jsonl \
        --truth data/historique-test/verite_terrain_ssis.csv
"""
import argparse
import csv
import datetime as dt
import hashlib
import hmac
import json
import os
import random
import secrets
import uuid

# --- Constantes ---
NAMESPACE_SSIS = uuid.UUID("6ba7b810-9dad-11d1-80b4-00c04fd430c8")

# Profils des 5 flux SSIS : (nom, volume median, ecart-type, creneaux)
FLOWS = {
    "FACTURES":      {"median": 2300, "sigma": 400, "heure": [0, 6, 12, 18]},
    "OA_HEADS":      {"median": 350,  "sigma": 80,  "heure": [0, 6, 12, 18]},
    "OA_LINES":      {"median": 1800, "sigma": 350, "heure": [0, 6, 12, 18]},
    "FOURNISSEURS":  {"median": 120,  "sigma": 30,  "heure": [0, 6, 12, 18]},
    "OPERATEURS":    {"median": 50,   "sigma": 15,  "heure": [0, 6, 12, 18]},
}

# Anomalies injectees : (label, proba par flux par mois, description)
ANOMALIES = [
    ("volume_haut",       0.25, "volume x 50 a x 100"),
    ("volume_bas",        0.25, "volume / 10"),
    ("export_vide",       0.20, "export vide en semaine"),
    ("variation_brutale", 0.15, "volume x 20 vs export precedent"),
    ("ecart_creneau",     0.15, "volume hors norme pour l'heure"),
]

DEST_DIRS = {
    "FACTURES":     "/site/wwwroot/wwwroot/files/facture/",
    "OA_HEADS":     "/site/wwwroot/wwwroot/import/",
    "OA_LINES":     "/site/wwwroot/wwwroot/import/",
    "FOURNISSEURS": "/site/wwwroot/wwwroot/import/",
    "OPERATEURS":   "/site/wwwroot/wwwroot/import/",
}


def pseudonymize(name: str, key: bytes) -> str:
    return hmac.new(key, name.encode("utf-8"), hashlib.sha256).hexdigest()


def det_uuid(*parts: str) -> str:
    return str(uuid.uuid5(NAMESPACE_SSIS, "|".join(str(p) for p in parts)))


def fmt_iso(t: dt.datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%S+01:00")


def fake_csv_name(flow: str, t: dt.datetime, rnd: random.Random) -> str:
    """Nom realiste : FLUX_AAAAMMJJ_HHMMSS_NNNNN.csv"""
    stamp = t.strftime("%Y%m%d_%H%M%S")
    suffix = rnd.randint(10000, 99999)
    return f"{flow}_{stamp}_{suffix}.csv"


def gen_volume(base_median: int, sigma: int, heure: int, rnd: random.Random) -> int:
    """Volume 'normal' : depend de l'heure (croissance au fil de la journee)."""
    facteur_heure = {0: 0.3, 6: 0.6, 12: 1.0, 18: 1.4}[heure]
    base = base_median * facteur_heure
    return max(1, int(rnd.gauss(base, sigma * facteur_heure)))


def injecter_anomalie(volume: int, flow: str, kind: str, rnd: random.Random) -> int:
    """Retourne le volume apres injection de l'anomalie."""
    if kind == "volume_haut":
        return int(volume * rnd.uniform(50, 100))
    if kind == "volume_bas":
        return max(1, int(volume / 10))
    if kind == "export_vide":
        return 0
    if kind == "variation_brutale":
        return int(volume * rnd.uniform(15, 25))
    if kind == "ecart_creneau":
        return int(volume * rnd.uniform(5, 15))
    return volume


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--days", type=int, default=90, help="Nombre de jours a generer")
    ap.add_argument("--start", default="2026-07-18", help="Date de debut (AAAA-MM-JJ)")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", default="data/historique-test/events-ssis-fictif.jsonl")
    ap.add_argument("--truth", default="data/historique-test/verite_terrain_ssis.csv")
    ap.add_argument("--secret", default="data/historique-test/secret-ssis.key")
    args = ap.parse_args()

    rnd = random.Random(args.seed)
    start = dt.date.fromisoformat(args.start)

    # Cle secrete pour pseudonymiser
    if os.path.exists(args.secret):
        with open(args.secret, "rb") as f:
            secret = f.read()
    else:
        secret = secrets.token_bytes(32)
        os.makedirs(os.path.dirname(os.path.abspath(args.secret)), exist_ok=True)
        with open(args.secret, "wb") as f:
            f.write(secret)

    events = []
    truth = []

    # Plan des anomalies : pour chaque flux, ~1 anomalie par mois
    plan_anomalies = {}   # (flow, jour_index) -> kind
    for flow in FLOWS:
        for _ in range(int(args.days / 30)):  # ~1 par mois
            jour = rnd.randint(0, args.days - 1)
            kind = rnd.choices(
                [a[0] for a in ANOMALIES],
                weights=[a[1] for a in ANOMALIES],
            )[0]
            plan_anomalies[(flow, jour)] = kind

    total_events = 0
    total_anomalies = 0

    for d in range(args.days):
        day = start + dt.timedelta(days=d)

        for flow, profil in FLOWS.items():
            prev_volume = None
            for heure in profil["heure"]:
                t = dt.datetime.combine(day, dt.time(heure, rnd.randint(0, 59), rnd.randint(0, 59)))

                # Volume normal
                volume = gen_volume(profil["median"], profil["sigma"], heure, rnd)

                # Anomalie ?
                kind = plan_anomalies.get((flow, d))
                label = "normal"
                if kind:
                    volume = injecter_anomalie(volume, flow, kind, rnd)
                    label = kind
                    # Verifier que l'anomalie ne s'applique qu'une fois par jour et par flux
                    plan_anomalies.pop((flow, d), None)
                    total_anomalies += 1

                # Creer les 3 evenements (run_start, file_attempt, run_end)
                run_id = det_uuid("run", flow, t.isoformat(), "Synthetique")
                file_name = fake_csv_name(flow, t, rnd)
                pseudo = pseudonymize(file_name, secret)
                file_size = max(1, volume * rnd.randint(80, 150))  # ~100 octets par ligne

                # run_start
                events.append({
                    "event_id": det_uuid("event", "run_start", flow, t.isoformat()),
                    "timestamp": fmt_iso(t),
                    "event_type": "run_start",
                    "run_id": run_id,
                    "flow": flow,
                    "mode": "Synthetique",
                    "host": "SABCDEV601",
                    "source_path": f"E:\\data-workspace\\projectSSIS\\Export\\{file_name}",
                    "target_path": DEST_DIRS[flow],
                    "total_files": 1,
                    "folders": 0,
                    "max_attempts": None,
                })

                # file_attempt
                status = "succes" if volume > 0 else "echec"
                events.append({
                    "event_id": det_uuid("event", "file_attempt", flow, t.isoformat(), "1"),
                    "timestamp": fmt_iso(t + dt.timedelta(seconds=2)),
                    "event_type": "file_attempt",
                    "run_id": run_id,
                    "flow": flow,
                    "mode": "Synthetique",
                    "host": "SABCDEV601",
                    "folder": ".",
                    "file_name": pseudo,
                    "file_size": file_size,
                    "checksum": None,
                    "attempt": 1,
                    "attempt_duration_ms": rnd.randint(500, 3000),
                    "remote_size": file_size if status == "succes" else None,
                    "status": status,
                    "error_message": "" if status == "succes" else "Export vide",
                    "target_path": DEST_DIRS[flow],
                    "rows": volume,   # champ utilise par features.py
                })

                # run_end
                events.append({
                    "event_id": det_uuid("event", "run_end", flow, t.isoformat()),
                    "timestamp": fmt_iso(t + dt.timedelta(seconds=3)),
                    "event_type": "run_end",
                    "run_id": run_id,
                    "flow": flow,
                    "mode": "Synthetique",
                    "host": "SABCDEV601",
                    "files_total": 1,
                    "files_ok": 1 if status == "succes" else 0,
                    "files_failed": 0 if status == "succes" else 1,
                    "total_duration_ms": rnd.randint(2000, 5000),
                    "exit_code": 0 if status == "succes" else 2,
                    "status": "ok" if status == "succes" else "erreur",
                    "error_message": "" if status == "succes" else "Export vide",
                })

                # Verite terrain
                truth.append({
                    "run_start": t.strftime("%Y-%m-%d %H:%M"),
                    "flow": flow,
                    "heure": f"{heure:02d}:00",
                    "label": label,
                    "volume": volume,
                    "fichier": file_name,
                })

                total_events += 3
                prev_volume = volume

    # Ecriture JSONL (UTF-8 sans BOM)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        for ev in events:
            f.write(json.dumps(ev, ensure_ascii=False, separators=(",", ":")) + "\n")

    # Ecriture verite terrain
    with open(args.truth, "w", encoding="utf-8", newline="") as f:
        wr = csv.DictWriter(f, fieldnames=list(truth[0].keys()))
        wr.writeheader()
        wr.writerows(truth)

    # Bilan
    labels = {}
    for r in truth:
        labels[r["label"]] = labels.get(r["label"], 0) + 1

    print(f"Evenements generes : {total_events}")
    print(f"Runs               : {total_events // 3}")
    print(f"Anomalies injectees: {total_anomalies}")
    print(f"Sortie JSONL       : {args.out}")
    print(f"Verite terrain     : {args.truth}")
    print(f"Cle secrete        : {args.secret}")
    print("Repartition des etiquettes :")
    for label, count in sorted(labels.items()):
        print(f"  {label:<22} {count}")


if __name__ == "__main__":
    main()