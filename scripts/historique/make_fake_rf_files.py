#!/usr/bin/env python3
"""
make_fake_rf_files.py : genere des fichiers RF FICTIFS (PDF/TIF) dans des dossiers
dates, pour tester le script PowerShell Transfert-RF.v4.ps1.

Chaque fichier contient un contenu different (padding aleatoire) pour que le
controle delta SHA-256 du script PS le considere comme nouveau a chaque run.

Usage :
  python make_fake_rf_files.py                     # 165 fichiers pour hier
  python make_fake_rf_files.py --day 2026-11-02    # 165 fichiers pour une date
  python make_fake_rf_files.py --days 7            # 7 jours consecutifs
  python make_fake_rf_files.py --files 20          # 20 fichiers seulement
  python make_fake_rf_files.py --out D:\\test\\RF    # dossier personnalise"""
import argparse
import datetime as dt
import os
import random
from pathlib import Path

# --- Contenus minimaux ---
MINIMAL_PDF = b"""%PDF-1.4
1 0 obj
<< /Type /Catalog /Pages 2 0 R >>
endobj
2 0 obj
<< /Type /Pages /Kids [3 0 R] /Count 1 >>
endobj
3 0 obj
<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>
endobj
xref
0 4
0000000000 65535 f 
trailer
<< /Size 4 /Root 1 0 R >>
startxref
200
%%EOF
"""

MINIMAL_TIF = bytes.fromhex("49492A00") + os.urandom(100)


def make_names(rnd, n, day):
    """Genere N noms UNIQUES, avec suffixes."""
    names = set()
    codes = [f"F{rnd.choice('ABCDEFGHIJKLMNOPQRSTUVWXYZ')}{rnd.randint(1, 600):05d}"
             for _ in range(max(n // 6, 1))]
    ref = 6710000000 + rnd.randint(0, 999999)
    i = 0
    while len(names) < n:
        code = codes[i % len(codes)]
        for k in range(rnd.randint(1, 6)):
            if len(names) >= n:
                break
            suffix = "" if k == 0 else f"_{k}"
            ext = "TIF" if rnd.random() < 0.01 else "PDF"
            names.add(f"RF_{day:%y%m%d}_{code}_{ref + i}{suffix}.{ext}")
        i += 1
    return list(names)[:n]


def generate_for_day(target_root, day, num_files, seed):
    rnd = random.Random(seed)
    folder = Path(target_root) / day.strftime("%Y-%m-%d")
    folder.mkdir(parents=True, exist_ok=True)

    names = make_names(rnd, num_files, day)
    created = 0
    for name in names:
        filepath = folder / name
        base = MINIMAL_TIF if name.upper().endswith(".TIF") else MINIMAL_PDF
        # Padding aleatoire : garantit un SHA-256 unique a chaque generation
        padding = b"%" + os.urandom(rnd.randint(200, 50000))
        filepath.write_bytes(base + padding)
        created += 1
    return created, folder


def main():
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("--day", default=None,
                    help="Date du dossier (YYYY-MM-DD). Defaut : hier")
    ap.add_argument("--days", type=int, default=1,
                    help="Nombre de jours consecutifs a generer (defaut: 1)")
    ap.add_argument("--files", type=int, default=165,
                    help="Nombre de fichiers par jour (defaut: 165)")
    ap.add_argument("--out", default=None,
                    help="Dossier racine. Defaut : <projet>/data/fake-share/PF_Ordres_Virements_Fournisseurs/RF")
    ap.add_argument("--seed", type=int, default=None,
                    help="Graine aleatoire (defaut : ordinale du jour)")
    args = ap.parse_args()

    # Chemin de sortie par defaut
    if args.out is None:
        # scripts/historique/make_fake_rf_files.py -> 3 parents pour atteindre la racine
        out = (Path(__file__).resolve().parent.parent.parent
               / "data" / "fake-share" / "PF_Ordres_Virements_Fournisseurs" / "RF")
    else:
        out = Path(args.out)

    # Date de depart
    if args.day:
        start = dt.date.fromisoformat(args.day)
    else:
        start = dt.date.today() - dt.timedelta(days=1)

    total = 0
    for d in range(args.days):
        day = start + dt.timedelta(days=d)
        seed = args.seed if args.seed is not None else day.toordinal()
        n, folder = generate_for_day(out, day, args.files, seed)
        total += n
        print(f"  {day} : {n} fichiers crees dans {folder}")

    print(f"\nTotal : {total} fichiers generes dans {out}")
    print(f"\nPour tester : .\\Transfert-RF.v4.ps1 -Mode Test")


if __name__ == "__main__":
    main()