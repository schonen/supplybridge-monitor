#!/usr/bin/env python3
"""Contrôle statique des dashboards Grafana provisionnés (aucune connexion requise).

Vérifie : les 8 dashboards attendus, la séparation stricte PDF / TIF / CSV dans chaque requête, la présence du filtre de mode,
l'absence de données écrites en dur, de secrets et de datasource inattendue, et la cohérence des variables.
Code retour 0 = conforme, 1 = au moins une non-conformité.   Usage : python scripts/grafana/check_dashboards.py
"""
import json, pathlib, re, sys

DIR = pathlib.Path(__file__).resolve().parents[2] / "grafana" / "dashboards"
CSV = {"FOURNISSEURS", "OPERATEURS", "OA_HEADS", "OA_LINES", "FACTURES"}
ALL = CSV | {"OA_PDF", "FACTURES_PHYSIQUES", "RF"}
EXPECTED = {  # uid -> flux autorisés
    "oa-operationnel": {"OA_PDF"}, "oa-historique": {"OA_PDF"},
    "factures-operationnel": {"FACTURES_PHYSIQUES"}, "factures-historique": {"FACTURES_PHYSIQUES"},
    "rf-operationnel": {"RF"}, "rf-historique": {"RF"},
    "ssis-operationnel": CSV, "ssis-historique": CSV,
}
errors = []
def err(uid, msg): errors.append(f"[{uid}] {msg}")

files = {p.stem: p for p in DIR.glob("*.json")}
if set(files) != set(EXPECTED):
    err("global", f"dashboards présents {sorted(files)} != attendus {sorted(EXPECTED)}")

for uid, allowed in EXPECTED.items():
    if uid not in files: continue
    d = json.loads(files[uid].read_text(encoding="utf-8"))
    if d.get("uid") != uid: err(uid, "uid différent du nom de fichier")
    if d.get("id") is not None: err(uid, "id doit être null (provisioning)")
    defined = {v["name"] for v in d["templating"]["list"]} | {"__interval", "__from", "__to"}
    ids = [p["id"] for p in d["panels"]]
    if len(ids) != len(set(ids)): err(uid, "identifiants de panneaux dupliqués")
    raw = files[uid].read_text(encoding="utf-8")
    if re.search(r"(password|secret|token|apikey)\"\s*:\s*\"[^\"]+", raw, re.I): err(uid, "secret possible dans le JSON")
    for p in d["panels"]:
        g = p["gridPos"]
        if g["x"] < 0 or g["x"] + g["w"] > 24: err(uid, f"panneau « {p['title']} » hors grille")
        if p["type"] == "text": continue
        if p.get("datasource", {}).get("uid") != "pg-supervision": err(uid, f"« {p['title']} » : datasource inattendue")
        if p["type"] in ("stat", "table", "timeseries", "barchart", "state-timeline") and \
           "noValue" not in p["fieldConfig"]["defaults"]: err(uid, f"« {p['title']} » : noValue absent")
        for t in p["targets"]:
            if t["datasource"].get("uid") != "pg-supervision": err(uid, f"« {p['title']} » : cible sur une autre datasource")
            q = t["rawSql"]
            if "mode = '${mode}'" not in q: err(uid, f"« {p['title']} » : filtre mode absent")
            if not re.search(r"\bflow\b", q): err(uid, f"« {p['title']} » : aucun filtre de flux")
            if re.search(r"generate_series|random\(\)|SELECT\s+\d+(\.\d+)?\s*(AS\b|,|$)|VALUES\s*\(\s*\d", q, re.I): err(uid, f"« {p['title']} » : donnée écrite en dur ?")
            lits = set(re.findall(r"'([A-Z][A-Z_]+)'", q)) & ALL
            if not lits <= allowed: err(uid, f"« {p['title']} » : flux interdit(s) {sorted(lits - allowed)}")
            for v in re.findall(r"\$\{(\w+)", q) + re.findall(r"\$(type_csv)\b", q):
                if v not in defined: err(uid, f"« {p['title']} » : variable ${v} non définie")
    flows_seen = set()
    for p in d["panels"]:
        for t in p.get("targets", []): flows_seen |= set(re.findall(r"'([A-Z][A-Z_]+)'", t["rawSql"])) & ALL
    if flows_seen != allowed: err(uid, f"flux couverts {sorted(flows_seen)} != {sorted(allowed)}")
    if len(d["panels"]) == 0: err(uid, "aucun panneau")

if errors:
    print("\n".join(errors)); print(f"\n{len(errors)} non-conformité(s)"); sys.exit(1)
print(f"OK : {len(EXPECTED)} dashboards conformes (séparation PDF/TIF/CSV, filtres, datasource, variables).")
