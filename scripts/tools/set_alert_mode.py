"""
set_alert_mode.py : aligne les règles d'alerte Grafana sur les données de PRODUCTION.

Contexte
    Les règles (grafana/provisioning/alerting/alert-rules.yml) filtrent leurs requêtes SQL sur un « mode » de
    données : mode = 'Synthetique', mode IN ('Synthetique', 'Test'), etc. Livrées sur les données fictives de
    recette, elles ne verraient AUCUN événement réel. Ce script remplace chacun de ces filtres par
    mode = 'Production'.

Utilisation (depuis la racine du projet)
    python scripts/tools/set_alert_mode.py            applique la modification
    python scripts/tools/set_alert_mode.py --check    vérifie seulement, sans rien écrire

    Puis redémarrer Grafana pour qu'il relise les règles :  docker compose restart grafana

Codes de sortie
    0   tous les filtres sont sur Production (déjà le cas, ou corrigés)
    1   --check : au moins un filtre n'est pas sur Production
    2   erreur : fichier illisible, ou aucun filtre de mode reconnu (le format du fichier a changé)

Garanties
    - Idempotent : relancé sur un fichier déjà correct, il ne le réécrit pas.
    - Seuls les filtres de mode sont modifiés ; le reste du fichier est conservé octet pour octet, y compris les
      fins de ligne (LF ou CRLF) : le diff Git ne montre que les lignes réellement changées.
    - Écriture atomique : le fichier est d'abord écrit à côté, puis substitué. Une coupure en cours d'écriture ne
      laisse jamais un fichier de règles tronqué.
"""
import argparse
import os
import re
import sys
import tempfile
from pathlib import Path

TARGET_MODE = "Production"

RULES_FILE = Path(__file__).resolve().parents[2] / "grafana" / "provisioning" / "alerting" / "alert-rules.yml"

# Les deux formes de filtre présentes dans les requêtes SQL des règles :
#     mode = 'Synthetique'
#     mode IN ('Synthetique', 'Test')
# \b évite de capter un nom plus long qui finirait par « mode » (par exemple « submode »).
_MODE_FILTER = re.compile(
    r"\bmode\s*=\s*'(?P<equals>[^']*)'"
    r"|\bmode\s+IN\s*\((?P<members>[^)]*)\)",
    re.IGNORECASE,
)


def _is_target(match):
    """Vrai si ce filtre vise déjà exactement le mode cible (et lui seul)."""
    return match.group("equals") == TARGET_MODE


def _replacement(_match):
    return f"mode = '{TARGET_MODE}'"


def analyse(text):
    """Retourne (nombre total de filtres, nombre déjà sur le mode cible)."""
    filters = list(_MODE_FILTER.finditer(text))
    return len(filters), sum(1 for m in filters if _is_target(m))


def rewrite(text):
    """Retourne le texte dont tous les filtres de mode visent le mode cible."""
    return _MODE_FILTER.sub(_replacement, text)


def _write_atomically(path, data):
    """Écrit les octets dans un fichier temporaire voisin, puis le substitue au fichier d'origine."""
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=path.name + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as tmp:
            tmp.write(data)
        os.replace(tmp_name, path)
    except BaseException:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def main(argv=None):
    parser = argparse.ArgumentParser(description="Aligne les règles d'alerte Grafana sur la production.")
    parser.add_argument("--check", action="store_true", help="vérifie sans modifier le fichier")
    args = parser.parse_args(argv)

    try:
        # Lecture en octets puis décodage : aucune conversion de fin de ligne, quel que soit le système
        text = RULES_FILE.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        print(f"ERREUR : lecture impossible de {RULES_FILE} : {exc}", file=sys.stderr)
        return 2

    total, already = analyse(text)
    if total == 0:
        print(f"ERREUR : aucun filtre de mode trouvé dans {RULES_FILE.name}. Le format du fichier a-t-il changé ?",
              file=sys.stderr)
        return 2

    to_fix = total - already
    if to_fix == 0:
        print(f"Rien à faire : les {total} filtres de {RULES_FILE.name} visent déjà '{TARGET_MODE}'.")
        return 0

    if args.check:
        print(f"{to_fix} filtre(s) sur {total} ne visent pas '{TARGET_MODE}' dans {RULES_FILE.name}.")
        return 1

    new_text = rewrite(text)
    if analyse(new_text) != (total, total):          # garde-fou : on ne publie jamais un résultat incomplet
        print("ERREUR : la réécriture n'a pas abouti, le fichier n'est pas modifié.", file=sys.stderr)
        return 2

    _write_atomically(RULES_FILE, new_text.encode("utf-8"))
    print(f"{to_fix} filtre(s) sur {total} réglé(s) sur '{TARGET_MODE}' dans {RULES_FILE.name}.")
    print("Redémarrer Grafana pour appliquer : docker compose restart grafana")
    return 0


if __name__ == "__main__":
    sys.exit(main())