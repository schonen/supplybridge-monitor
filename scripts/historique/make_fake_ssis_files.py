#!/usr/bin/env python3
"""
make_fake_ssis_files.py : genere des fichiers CSV FICTIFS (exports SSIS)
dans une outbox par flux, pour tester Transfert-SSIS.ps1.

Chaque fichier a un contenu different (lignes + padding) pour que le
controle delta SHA-256 du script PS le considere comme nouveau.

Flux : FACTURES, OA_HEADS, OA_LINES, FOURNISSEURS, OPERATEURS
Noms : SABC_PF_<FLUX>_yyyyMMdd_HHmmss_NNN.csv (proches du package reel)

Usage :
  python make_fake_ssis_files.py
  python make_fake_ssis_files.py --files 5 --all-flows
  python make_fake_ssis_files.py --flow FACTURES --files 10
  python make_fake_ssis_files.py --day 2026-11-03 --out D:\\SSIS_DEV\\outbox
  python make_fake_ssis_files.py --days 3 --files 3
"""
from __future__ import annotations

import argparse
import datetime as dt
import os
import random
from pathlib import Path

FLOWS = ("OA_HEADS", "OA_LINES", "FACTURES", "FOURNISSEURS", "OPERATEURS")

# En-tetes minimaux inspires des extracts M3 (simplifies)
HEADERS = {
    "FACTURES": "CODE_FOURNISSEUR;NUM_FACTURE;NUMERO_OA;MONTANT;LAST_DATE_UPDATE;DATE_CREATION",
    "OA_HEADS": "NUM_OA;CODE_FSSEUR;MONTANT_OA;DEVISE;ETB_OA;DATE_CREATION;LAST_DATE_UPDATE",
    "OA_LINES": "NUM_OA;LIGNE;ARTICLE;QTE;MONTANT;DATE_CREATION",
    "FOURNISSEURS": "CODE;NOM;NIF;PAYS;STATUT;DATE_CREATION;LAST_DATE_UPDATE",
    "OPERATEURS": "IdentifiantM3;EMAIL;NomPrenom;Statut;Language;DATE_CREATION;LAST_UPDATE_DATE",
}


def default_outbox() -> Path:
    # scripts/make_fake_ssis_files.py -> parent = scripts, parent.parent = racine projet
    root = Path(__file__).resolve().parent.parent
    return root / "data" / "fake-ssis-outbox"


def row_for(flow: str, i: int, day: dt.date, rnd: random.Random) -> str:
    d = day.strftime("%Y%m%d")
    if flow == "FACTURES":
        return (
            f'"FS{rnd.randint(1000, 9999)}";"FAC{d}{i:04d}";'
            f'"OA{rnd.randint(100000, 999999)}";{rnd.randint(1000, 500000)};'
            f"{d};{d}"
        )
    if flow == "OA_HEADS":
        return (
            f"OA{rnd.randint(100000, 999999)};FS{rnd.randint(1000, 9999)};"
            f"{rnd.randint(10000, 999999)};XAF;001;{d};{d}"
        )
    if flow == "OA_LINES":
        return (
            f"OA{rnd.randint(100000, 999999)};{i};ART{rnd.randint(100, 999)};"
            f"{rnd.randint(1, 50)};{rnd.randint(100, 50000)};{d}"
        )
    if flow == "FOURNISSEURS":
        nom = f'"FOURNISSEUR {rnd.randint(1, 999)} TEST"'
        return (
            f"FS{rnd.randint(1000, 9999)};{nom};"
            f"{rnd.randint(100000000, 999999999)};CM;0;{d};{d}"
        )
    # OPERATEURS
    return (
        f"U{rnd.randint(1000, 9999)};user{i}@example.test;"
        f"Nom Prenom {i};0;FR;{d};{d}"
    )


def generate_file(
    folder: Path,
    flow: str,
    day: dt.date,
    stamp: str,
    seq: int,
    n_rows: int,
    rnd: random.Random,
) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    name = f"SABC_PF_{flow}_{day.strftime('%Y%m%d')}_{stamp}_{seq:03d}.csv"
    path = folder / name
    lines = [HEADERS[flow]]
    for i in range(1, n_rows + 1):
        lines.append(row_for(flow, i, day, rnd))
    # padding unique pour SHA-256 different a chaque generation
    pad = "".join(rnd.choice("abcdefghijklmnopqrstuvwxyz0123456789") for _ in range(rnd.randint(16, 64)))
    lines.append(f"#pad;{pad}")
    path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    return path


def main() -> None:
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("--day", default=None, help="Date logique YYYY-MM-DD (defaut: aujourd'hui)")
    ap.add_argument("--days", type=int, default=1, help="Nombre de jours consecutifs")
    ap.add_argument("--files", type=int, default=5, help="Fichiers par flux et par jour")
    ap.add_argument("--rows", type=int, default=12, help="Lignes de donnees par CSV (hors en-tete)")
    ap.add_argument(
        "--flow",
        action="append",
        dest="flows",
        choices=list(FLOWS),
        help="Limiter a un flux (repeter l'option). Defaut: tous",
    )
    ap.add_argument("--all-flows", action="store_true", help="Tous les flux (defaut si --flow absent)")
    ap.add_argument("--out", default=None, help="Racine outbox (defaut: data/fake-ssis-outbox)")
    ap.add_argument("--seed", type=int, default=None, help="Graine aleatoire")
    args = ap.parse_args()

    out = Path(args.out) if args.out else default_outbox()
    flows = list(args.flows) if args.flows else list(FLOWS)

    if args.day:
        start = dt.date.fromisoformat(args.day)
    else:
        start = dt.date.today()

    total = 0
    for d in range(args.days):
        day = start + dt.timedelta(days=d)
        seed = args.seed if args.seed is not None else (day.toordinal() * 17 + d)
        rnd = random.Random(seed)
        # horodatage dans le nom (change a chaque run si lance a des secondes differentes)
        stamp = dt.datetime.now().strftime("%H%M%S")
        if args.days > 1:
            stamp = f"{day.strftime('%H%M%S')}" if False else f"{12 + d:02d}{rnd.randint(0, 59):02d}{rnd.randint(0, 59):02d}"

        for flow in flows:
            folder = out / flow
            for seq in range(1, args.files + 1):
                p = generate_file(folder, flow, day, stamp, seq, max(1, args.rows), rnd)
                total += 1
                print(f"  {p.relative_to(out) if p.is_relative_to(out) else p}")

    print(f"\nTotal : {total} fichier(s) dans {out}")
    print("Test :")
    print(r'  .\Transfert-SSIS.ps1 -Mode Test -AllFlows')
    print(r'  .\Transfert-SSIS.ps1 -Mode Test -OutboxRoot "' + str(out) + r'" -AllFlows')


if __name__ == "__main__":
    main()