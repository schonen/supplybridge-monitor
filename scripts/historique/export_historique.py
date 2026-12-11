#!/usr/bin/env python3
"""
export_historique.py : transforme un journal Transfert-RF (v1) en evenements JSONL
au meme contrat que ceux de la v2, pour import dans PostgreSQL.

Regles de transformation :
  - Chaque ligne du journal est parsee par regex.
  - Les runs sont identifies par leur timestamp de debut (00:30 ou 12:00).
  - Les event_id et run_id sont DETERMINISTES (UUID v5) : import rejouable sans doublon.
  - Les noms de fichiers sont PSEUDONYMISES par HMAC-SHA256 avec une cle secrete.
  - Les champs absents du journal v1 (checksum, remote_size) restent vides.
  - La duree des runs et des tentatives est calculee a partir des timestamps.
  - Le mode est configurable (Historique, Test, Production, Synthetique).
"""
import argparse
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import secrets
import sys
import uuid

# Namespace UUID pour les identifiants deterministes
NAMESPACE_HIST = uuid.UUID("6ba7b810-9dad-11d1-80b4-00c04fd430c8")

# Regex pour parser les lignes du journal
RE_LINE = re.compile(
    r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) "
    r"\[(?P<level>INFO|SUCCES|ERREUR|ATTENTE)\] "
    r"(?P<msg>.*)$"
)
RE_TENTATIVE = re.compile(r"^Tentative (?P<n>\d+) : (?P<name>.+)$")
RE_ECHEC = re.compile(r"^Echec tentative (?P<n>\d+) : (?P<name>.+)$")
RE_SUCCES = re.compile(r"^\[(?P<cur>\d+)/(?P<total>\d+)\] SUCCES - (?P<name>.+?) -> (?P<dest>.+)$")
RE_DOSSIER = re.compile(r"^DOSSIER : (?P<date>\d{4}-\d{2}-\d{2})$")
RE_DEBUT = re.compile(r"^DEBUT DE LA ROUTINE DE TRANSFERT RF$")
RE_FIN = re.compile(r"^FIN DE LA ROUTINE AU REVOIR$")


def pseudonymize(name: str, secret_key: bytes) -> str:
    """Pseudonymise un nom de fichier par HMAC-SHA256."""
    return hmac.new(secret_key, name.encode("utf-8"), hashlib.sha256).hexdigest()


def det_uuid(*parts: str) -> str:
    """UUID v5 deterministe a partir de plusieurs chaines."""
    content = "|".join(str(p) for p in parts)
    return str(uuid.uuid5(NAMESPACE_HIST, content))


def parse_datetime(ts: str) -> str:
    """Convertit un timestamp en ISO 8601 avec offset."""
    dt_obj = dt.datetime.strptime(ts, "%Y-%m-%d %H:%M:%S")
    return dt_obj.strftime("%Y-%m-%dT%H:%M:%S+01:00")


def parse_ts(ts: str) -> dt.datetime:
    """Parse un timestamp en objet datetime."""
    return dt.datetime.strptime(ts, "%Y-%m-%d %H:%M:%S")


def export(log_path: str, out_path: str, secret_key: bytes, mode: str = "Historique"):
    """Lit le journal et produit les evenements JSONL."""

    events = []
    run_id = None
    run_start_ts = None      # timestamp texte (pour ID deterministe)
    run_start_dt = None      # timestamp datetime (pour calcul duree)
    run_total_files = 0
    run_ok = 0
    run_failed = 0
    run_folder = None

    # Suivi par fichier (pour calculer attempt_duration_ms)
    current_attempt = 0
    current_file = None
    current_file_ts = None   # timestamp de la derniere tentative (pour duree)

    # Compteurs
    total_runs = 0
    total_attempts = 0
    total_success = 0
    total_failed = 0

    with open(log_path, "r", encoding="utf-8") as f:
        for line_num, line in enumerate(f, start=1):
            line = line.rstrip("\n")
            if not line:
                continue

            m = RE_LINE.match(line)
            if not m:
                continue

            ts = m.group("ts")
            level = m.group("level")
            msg = m.group("msg")
            current_dt = parse_ts(ts)

            # --- Debut de run ---
            if RE_DEBUT.match(msg):
                run_start_ts = ts
                run_start_dt = current_dt
                run_id = det_uuid("run", ts, mode)
                total_runs += 1
                events.append({
                    "event_id": det_uuid("event", "run_start", ts, mode),
                    "timestamp": parse_datetime(ts),
                    "event_type": "run_start",
                    "run_id": run_id,
                    "flow": "RF",
                    "mode": mode,
                    "host": "historique",
                    "source_path": None,
                    "target_path": None,
                    "total_files": 0,
                    "folders": 0,
                    "max_attempts": None,
                })
                run_total_files = 0
                run_ok = 0
                run_failed = 0
                continue

            # --- Fin de run ---
            if RE_FIN.match(msg):
                if run_id:
                    # Calcul de la duree du run
                    duration_ms = None
                    if run_start_dt:
                        duration_ms = int((current_dt - run_start_dt).total_seconds() * 1000)

                    events.append({
                        "event_id": det_uuid("event", "run_end", ts, mode),
                        "timestamp": parse_datetime(ts),
                        "event_type": "run_end",
                        "run_id": run_id,
                        "flow": "RF",
                        "mode": mode,
                        "host": "historique",
                        "files_total": run_total_files,
                        "files_ok": run_ok,
                        "files_failed": run_failed,
                        "total_duration_ms": duration_ms,
                        "exit_code": 3 if (run_failed > 0 or run_ok < run_total_files) else 0,
                        "status": "interrompu" if (run_failed > 0 or run_ok < run_total_files) else "ok",
                        "error_message": "",
                    })
                run_id = None
                run_start_dt = None
                continue

            # --- Total fichiers ---
            if msg.startswith("Total fichiers a transferer :"):
                try:
                    n = int(msg.split(":")[-1].strip())
                    # Mettre a jour le dernier run_start (parcours inverse)
                    for ev in reversed(events):
                        if ev["event_type"] == "run_start" and ev["run_id"] == run_id:
                            ev["total_files"] = n
                            break
                    run_total_files = n
                except ValueError:
                    pass
                continue

            # --- Debut de dossier ---
            dm = RE_DOSSIER.match(msg)
            if dm:
                run_folder = dm.group("date")
                continue

            # --- Tentative ---
            tm = RE_TENTATIVE.match(msg)
            if tm:
                current_attempt = int(tm.group("n"))
                current_file = tm.group("name")
                current_file_ts = current_dt
                total_attempts += 1
                continue

            # --- Echec ---
            em = RE_ECHEC.match(msg)
            if em:
                name = em.group("name")
                if run_id:
                    pseudo = pseudonymize(name, secret_key)
                    # Calcul de la duree de la tentative
                    attempt_duration_ms = None
                    if current_file_ts:
                        attempt_duration_ms = int((current_dt - current_file_ts).total_seconds() * 1000)

                    events.append({
                        "event_id": det_uuid("event", "file_attempt", ts, name, str(current_attempt), mode),
                        "timestamp": parse_datetime(ts),
                        "event_type": "file_attempt",
                        "run_id": run_id,
                        "flow": "RF",
                        "mode": mode,
                        "host": "historique",
                        "folder": run_folder,
                        "file_name": pseudo,
                        "file_size": None,
                        "checksum": None,
                        "attempt": current_attempt,
                        "attempt_duration_ms": attempt_duration_ms,
                        "remote_size": None,
                        "status": "echec",
                        "error_message": "Echec historique",
                        "target_path": None,
                    })
                total_failed += 1
                current_file_ts = current_dt
                continue

            # --- Succes ---
            sm = RE_SUCCES.match(msg)
            if sm:
                name = sm.group("name")
                if run_id:
                    pseudo = pseudonymize(name, secret_key)
                    # Calcul de la duree de la tentative
                    attempt_duration_ms = None
                    if current_file_ts:
                        attempt_duration_ms = int((current_dt - current_file_ts).total_seconds() * 1000)

                    events.append({
                        "event_id": det_uuid("event", "file_attempt", ts, name, str(current_attempt), mode),
                        "timestamp": parse_datetime(ts),
                        "event_type": "file_attempt",
                        "run_id": run_id,
                        "flow": "RF",
                        "mode": mode,
                        "host": "historique",
                        "folder": run_folder,
                        "file_name": pseudo,
                        "file_size": None,
                        "checksum": None,
                        "attempt": current_attempt,
                        "attempt_duration_ms": attempt_duration_ms,
                        "remote_size": None,
                        "status": "succes",
                        "error_message": "",
                        "target_path": sm.group("dest"),
                    })
                run_ok += 1
                total_success += 1
                continue

    # Ecriture JSONL (UTF-8 sans BOM)
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        for ev in events:
            f.write(json.dumps(ev, ensure_ascii=False, separators=(",", ":")) + "\n")

    # Bilan
    print(f"Evenements generes : {len(events)}")
    print(f"Runs             : {total_runs}")
    print(f"Tentatives       : {total_attempts}")
    print(f"Succes           : {total_success}")
    print(f"Echecs           : {total_failed}")
    print(f"Taux d'echec     : {100 * total_failed / max(total_attempts, 1):.1f} %")
    print(f"Sortie           : {out_path}")


def load_or_create_secret(path: str) -> bytes:
    """Charge ou cree une cle secrete de 32 octets."""
    if os.path.exists(path):
        with open(path, "rb") as f:
            return f.read()
    else:
        key = secrets.token_bytes(32)
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, "wb") as f:
            f.write(key)
        print(f"Cle secrete creee : {path}")
        return key


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--log", required=True, help="Chemin du journal Transfert-RF")
    ap.add_argument("--out", required=True, help="Chemin de sortie JSONL")
    ap.add_argument("--secret", required=True, help="Chemin de la cle secrete (creee si absente)")
    ap.add_argument("--mode", default="Historique", choices=["Historique", "Test", "Production", "Synthetique"])
    args = ap.parse_args()

    if not os.path.exists(args.log):
        print(f"ERREUR : fichier introuvable : {args.log}", file=sys.stderr)
        sys.exit(1)

    secret_key = load_or_create_secret(args.secret)
    export(args.log, args.out, secret_key, args.mode)


if __name__ == "__main__":
    main()