#!/usr/bin/env python3
"""Génère les 8 dashboards Grafana de supervision (grafana/dashboards/*.json).

Aucune donnée n'est écrite dans les dashboards : tout est calculé par requête SQL sur la base de supervision
(datasource provisionnée uid « pg-supervision »). Usage :  python scripts/grafana/generate_dashboards.py
"""
import json
import pathlib

OUT = pathlib.Path(__file__).resolve().parents[2] / "grafana" / "dashboards"
DS = {"type": "grafana-postgresql-datasource", "uid": "pg-supervision"}
SSIS_FLOWS = ["FOURNISSEURS", "OPERATEURS", "OA_HEADS", "OA_LINES", "FACTURES"]
ST = "(succes','ignore')"
M = "mode = '${mode}'"
NO_DATA = "Aucune donnée disponible"
NA = "N/A"

# ------------------------------------------------------------------ définition des flux
FLUXES = {
    "oa": dict(code="OA_PDF", nom="OA", ext="PDF", uid_op="oa-operationnel", uid_hi="oa-historique", ver=10,
               tags=["oa"], titre="Ordres d'achat",
               note="Documents **OA au format PDF** uniquement (flux `OA_PDF`). Les CSV OA_HEADS et OA_LINES sont suivis "
                    "dans les dashboards *Exports SSIS* et n'apparaissent jamais ici. Le script vérifie tailles et SHA-256 "
                    "et archive après succès : ces détails sont visibles dans le JSON brut des événements."),
    "factures": dict(code="FACTURES_PHYSIQUES", nom="Factures", ext="TIF", uid_op="factures-operationnel",
                     uid_hi="factures-historique", ver=10, tags=["factures"], titre="Factures fournisseurs",
                     note="Documents **factures au format TIF** uniquement (flux `FACTURES_PHYSIQUES`). Le CSV FACTURES "
                          "appartient au flux SSIS et n'apparaît jamais ici. Cette routine n'archive pas les fichiers."),
    "rf": dict(code="RF", nom="RF", ext="PDF", uid_op="rf-operationnel", uid_hi="rf-historique", ver=10, tags=["rf"],
               titre="Réceptions fournisseurs",
               note="Documents **RF au format PDF** uniquement (flux `RF`)."),
}
NOT_COLLECTED = (
    "\n\n**Indicateurs non disponibles (aucune source de données aujourd'hui)** : fichiers *détectés* et fichiers *en attente*. "
    "Ils n'apparaissent donc pas comme chiffres. Collecte proposée : émettre, dans le journal JSONL existant, un événement "
    "`file_detected` (nombre de fichiers listés au début du run) puis le faire ingérer comme les autres événements."
)

# ------------------------------------------------------------------ briques de panneaux
class Dash:
    def __init__(self, uid, title, tags, version, desc, ops, ssis, flow_cond, refresh):
        self.uid, self.title, self.tags, self.version, self.desc = uid, title, tags, version, desc
        self.ops, self.ssis, self.fc, self.refresh = ops, ssis, flow_cond, refresh
        self.panels, self._id = [], 0

    def sql(self, s):
        return " ".join(s.replace("@M@", M).replace("@FC@", self.fc).split()) if "\n" not in s else \
            "\n".join(l.rstrip() for l in s.replace("@M@", M).replace("@FC@", self.fc).strip().splitlines())

    def add(self, p, x, y, w, h):
        self._id += 1
        p.update(id=self._id, gridPos={"x": x, "y": y, "w": w, "h": h}, datasource=DS)
        self.panels.append(p)

def target(sql, fmt="table", ref="A"):
    return {"datasource": DS, "editorMode": "code", "format": fmt, "rawQuery": True, "rawSql": sql, "refId": ref}

def thr(*steps):
    return {"mode": "absolute", "steps": [{"color": c, "value": v} for c, v in steps]}

NEUTRAL = thr(("blue", None))
FAIL = thr(("green", None), ("red", 1))

def stat(d, title, sql, x, y, w, h=4, unit="none", thresholds=NEUTRAL, desc="", mappings=None, text="auto",
         decimals=None, mode="background"):
    defaults = {"unit": unit, "thresholds": thresholds, "mappings": mappings or [], "noValue": NA,
                "color": {"mode": "thresholds"}}
    if decimals is not None:
        defaults["decimals"] = decimals
    d.add({"type": "stat", "title": title, "description": desc,
           "targets": [target(d.sql(sql))],
           "fieldConfig": {"defaults": defaults, "overrides": []},
           "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                       "colorMode": mode, "graphMode": "none", "textMode": text, "justifyMode": "center",
                       "orientation": "auto", "wideLayout": True, "showPercentChange": False}}, x, y, w, h)

def ov(name, props):
    return {"matcher": {"id": "byName", "options": name}, "properties": props}

def state_map(pairs):
    return [{"type": "value", "options": {k: {"text": k, "color": c, "index": i} for i, (k, c) in enumerate(pairs)}}]

def table(d, title, sql, x, y, w, h, desc="", overrides=None, sort=None):
    opts = {"showHeader": True, "cellHeight": "sm", "footer": {"show": False, "reducer": ["sum"], "fields": "", "countRows": False}}
    if sort:
        opts["sortBy"] = [{"displayName": sort, "desc": True}]
    d.add({"type": "table", "title": title, "description": desc, "targets": [target(d.sql(sql))],
           "fieldConfig": {"defaults": {"noValue": NO_DATA, "color": {"mode": "thresholds"}, "thresholds": NEUTRAL,
                                        "custom": {"align": "auto", "cellOptions": {"type": "auto"}, "inspect": True}},
                           "overrides": overrides or []},
           "options": opts}, x, y, w, h)

def ts(d, title, queries, x, y, w, h, unit="none", desc="", bars=False, stack=False, ptype="timeseries",
       mappings=None, minv=None, maxv=None, decimals=None):
    custom = {"drawStyle": "bars" if bars else "line", "lineWidth": 1, "fillOpacity": 70 if bars else 10,
              "showPoints": "auto", "spanNulls": False, "barAlignment": 0,
              "stacking": {"mode": "normal" if stack else "none", "group": "A"}}
    defaults = {"unit": unit, "noValue": NO_DATA, "custom": custom, "mappings": mappings or [],
                "color": {"mode": "palette-classic"}, "thresholds": NEUTRAL}
    if minv is not None: defaults["min"] = minv
    if maxv is not None: defaults["max"] = maxv
    if decimals is not None: defaults["decimals"] = decimals
    tg = [target(d.sql(q), "time_series", chr(65 + i)) for i, q in enumerate(queries)]
    p = {"type": ptype, "title": title, "description": desc, "targets": tg,
         "fieldConfig": {"defaults": defaults, "overrides": []},
         "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                     "tooltip": {"mode": "multi", "sort": "none"}}}
    if ptype == "state-timeline":
        defaults["custom"] = {"fillOpacity": 80, "lineWidth": 0}
        defaults["color"] = {"mode": "thresholds"}
        p["options"] = {"showValue": "never", "mergeValues": True, "rowHeight": 0.8, "alignValue": "center",
                        "legend": {"showLegend": True, "displayMode": "list", "placement": "bottom"},
                        "tooltip": {"mode": "single"}}
    d.add(p, x, y, w, h)

def barchart(d, title, sql, x, y, w, h, desc=""):
    d.add({"type": "barchart", "title": title, "description": desc, "targets": [target(d.sql(sql))],
           "fieldConfig": {"defaults": {"noValue": NO_DATA, "custom": {"fillOpacity": 80, "lineWidth": 1},
                                        "color": {"mode": "palette-classic"}, "thresholds": NEUTRAL}, "overrides": []},
           "options": {"orientation": "auto", "xTickLabelRotation": 0, "showValue": "auto", "stacking": "none",
                       "legend": {"showLegend": False, "displayMode": "list", "placement": "bottom"},
                       "tooltip": {"mode": "single"}}}, x, y, w, h)

def text(d, title, md, x, y, w, h):
    d.add({"type": "text", "title": title, "options": {"mode": "markdown", "content": md}}, x, y, w, h)

# ------------------------------------------------------------------ variables
def const(name, value, label=""):
    return {"type": "constant", "name": name, "label": label or name, "query": value, "hide": 2, "skipUrlSync": True,
            "current": {"selected": False, "text": value, "value": value},
            "options": [{"selected": True, "text": value, "value": value}]}

def custom(name, label, pairs, multi=False, all_value=None, include_all=False, default=None):
    opts = [{"selected": False, "text": t, "value": v} for t, v in pairs]
    q = ",".join(f"{t} : {v}" for t, v in pairs)
    v = {"type": "custom", "name": name, "label": label, "query": q, "multi": multi, "includeAll": include_all,
         "hide": 0, "skipUrlSync": False}
    if include_all:
        opts.insert(0, {"selected": True, "text": "All", "value": "$__all"})
        v["current"] = {"selected": True, "text": ["All"] if multi else "All", "value": ["$__all"] if multi else "$__all"}
        if all_value:
            v["allValue"] = all_value
    else:
        dflt = default or pairs[0][1]
        for o in opts:
            o["selected"] = o["value"] == dflt
        cur = next(o for o in opts if o["selected"])
        v["current"] = {"selected": True, "text": cur["text"], "value": cur["value"]}
    v["options"] = opts
    return v

def textbox(name, label):
    return {"type": "textbox", "name": name, "label": label, "query": "", "hide": 0,
            "current": {"selected": False, "text": "", "value": ""}, "options": [{"selected": True, "text": "", "value": ""}]}

def finish(d, variables, time_from):
    return {"annotations": {"list": []}, "editable": False, "fiscalYearStartMonth": 0, "graphTooltip": 1, "id": None,
            "uid": d.uid, "title": d.title, "description": d.desc, "tags": list(set(["supervision"] + d.tags)),
            "links": [{"type": "dashboards", "title": "Supervision M3 : tous les dashboards", "tags": ["supervision"],
                       "asDropdown": True, "includeVars": False, "keepTime": False, "icon": "external link",
                       "targetBlank": False, "tooltip": "", "url": ""}],
            "liveNow": False, "refresh": d.refresh, "schemaVersion": 39, "version": d.version, "timezone": "Africa/Douala",
            "style": "dark", "weekStart": "monday", "time": {"from": time_from, "to": "now"},
            "timepicker": {"refresh_intervals": ["10s", "30s", "1m", "5m", "15m", "1h"]},
            "templating": {"list": variables}, "panels": d.panels}

def fq(flows):
    return ", ".join(f"'{f}'" for f in flows)

# ------------------------------------------------------------------ constructions communes
TIMEOUT = "Aucune exécution enregistrée"

def kpi_rows(d, ssis):
    """Deux lignes de KPI opérationnels (période = sélecteur de temps, sauf mention « dernier »)."""
    fc = "@FC@"
    stat(d, "Dernière exécution",
         f"SELECT (EXTRACT(EPOCH FROM max(started_at)) * 1000)::bigint AS \"Dernière exécution\" FROM v_runs WHERE @M@ AND {fc}",
         0, 0, 4, unit="dateTimeFromNow", mode="value", desc="Début du dernier run de la routine, toutes périodes confondues.")
    d.panels[-1]["fieldConfig"]["defaults"]["noValue"] = TIMEOUT
    stat(d, "Statut du dernier traitement" + (" (tous types)" if ssis else ""),
         f"SELECT etat AS \"Statut\" FROM v_runs_etat WHERE @M@ AND {fc} ORDER BY started_at DESC LIMIT 1",
         4, 0, 4, text="value", desc="Statut réel du run le plus récent (un run planté est « interrompu »).",
         mappings=state_map([("ok", "green"), ("en_cours", "blue"), ("partiel", "orange"), ("interrompu", "red"), ("erreur", "red")]))
    d.panels[-1]["fieldConfig"]["defaults"]["noValue"] = TIMEOUT
    stat(d, "Dernier run réussi",
         f"SELECT (EXTRACT(EPOCH FROM max(ended_at)) * 1000)::bigint AS \"Dernier run réussi\" FROM v_runs WHERE @M@ AND {fc} AND status = 'ok'",
         8, 0, 4, unit="dateTimeFromNow", mode="value", desc="Fin du dernier run avec le statut ok.")
    d.panels[-1]["fieldConfig"]["defaults"]["noValue"] = TIMEOUT
    if ssis:
        lot = fq(SSIS_FLOWS)
        stat(d, "Types de CSV confirmés (26 h)",
             f"SELECT CASE WHEN EXISTS (SELECT 1 FROM transfer_events WHERE @M@ AND flow IN ({lot})) THEN "
             f"(SELECT count(DISTINCT flow) FROM transfer_events WHERE event_type = 'file_attempt' AND status IN ('succes','ignore') "
             f"AND @M@ AND flow IN ({lot}) AND event_ts > now() - interval '${{seuil_retard_h}} hours') END AS \"CSV confirmés\"",
             12, 0, 4, unit="suffix: / 5", thresholds=thr(("red", None), ("orange", 1), ("green", 5)),
             desc="Même règle que l'alerte « SSIS - Lot incomplet » : envoyé ou confirmé identique sur le portail depuis le délai (seuil_retard_h).")
    else:
        stat(d, "Dernier fichier transféré",
             f"SELECT (EXTRACT(EPOCH FROM max(event_ts)) * 1000)::bigint AS \"Dernier transfert\" FROM v_file_attempts WHERE @M@ AND {fc} AND status = 'succes'",
             12, 0, 4, unit="dateTimeFromNow", mode="value", desc="Dernière tentative avec le statut succes.")
        d.panels[-1]["fieldConfig"]["defaults"]["noValue"] = "Aucun transfert enregistré"
    stat(d, "Âge de la dernière donnée reçue",
         f"SELECT round((EXTRACT(EPOCH FROM now() - max(event_ts)) / 3600.0)::numeric, 1) AS \"Âge (h)\" FROM transfer_events WHERE @M@ AND {fc}",
         16, 0, 4, unit="h", thresholds=thr(("green", None), ("orange", 26), ("red", 36)),
         desc="Disponibilité des informations de supervision : ancienneté du dernier événement ingéré. Seuils alignés sur les alertes (36 h).")
    stat(d, "Anomalies actives",
         f"SELECT CASE WHEN EXISTS (SELECT 1 FROM transfer_events WHERE @M@ AND {fc}) THEN "
         f"(SELECT count(*) FROM v_anomalies WHERE @M@ AND {fc} AND resolved = FALSE) END AS \"Anomalies\"",
         20, 0, 4, thresholds=FAIL, desc="Anomalies non clôturées détectées par le détecteur. N/A tant qu'aucun événement n'est ingéré.")
    cnt = lambda cond: (f"SELECT CASE WHEN count(*) = 0 THEN NULL ELSE count(*) FILTER (WHERE {cond}) END AS \"n\" "
                        f"FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND {fc}")
    stat(d, "Fichiers transférés", cnt("status = 'succes'"), 0, 4, 4, thresholds=thr(("green", None)),
         desc="Tentatives au statut succes sur la période.")
    stat(d, "Déjà présents et vérifiés", cnt("status = 'ignore'"), 4, 4, 4, thresholds=thr(("blue", None)),
         desc="Tentatives au statut ignore (fichier confirmé identique sur le portail). N/A si le script n'émet jamais ce statut ; à confirmer à la validation.")
    stat(d, "Tentatives", f"SELECT NULLIF(count(*), 0) AS \"n\" FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND {fc}",
         8, 4, 4, desc="Nombre total de tentatives d'envoi (reprises comprises).")
    stat(d, "Tentatives en échec", cnt("status = 'echec'"), 12, 4, 4, thresholds=FAIL, desc="Tentatives au statut echec (un fichier peut être retenté).")
    stat(d, "Fichiers abandonnés",
         f"SELECT CASE WHEN count(*) = 0 THEN NULL ELSE count(*) FILTER (WHERE event_type = 'file_abandoned') END AS \"n\" "
         f"FROM transfer_events WHERE $__timeFilter(event_ts) AND @M@ AND {fc}",
         16, 4, 4, thresholds=FAIL, desc="Fichiers non envoyés après le nombre maximal de tentatives (événement file_abandoned) : échec définitif.")
    if ssis:
        stat(d, "Lignes exportées (période)",
             f"SELECT SUM(CASE WHEN raw->>'rows' ~ '^[0-9]+$' THEN (raw->>'rows')::bigint END) AS \"Lignes\" FROM transfer_events "
             f"WHERE event_type = 'file_attempt' AND status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND {fc}",
             20, 4, 4, unit="locale", desc="Somme des lignes (champ rows des événements) des CSV transférés.")
    else:
        stat(d, "Durée moyenne d'un run",
             f"SELECT round((avg(duree_ms) / 1000.0)::numeric, 1) AS \"s\" FROM v_runs WHERE $__timeFilter(started_at) AND status = 'ok' AND @M@ AND {fc}",
             20, 4, 4, unit="s", desc="Moyenne des runs terminés avec le statut ok sur la période.")

def runs_table(d, x, y, w, h, ssis):
    fl = "flow AS \"Type de CSV\", " if ssis else ""
    table(d, "Derniers runs",
          f"SELECT started_at AS \"Début\", {fl}etat AS \"Statut\", exit_code AS \"Code de sortie\", fichiers_ok AS \"Fichiers OK\", "
          f"fichiers_ko AS \"Échecs\", round((duree_ms / 1000.0)::numeric, 1) AS \"Durée (s)\" "
          f"FROM v_runs_etat WHERE $__timeFilter(started_at) AND @M@ AND @FC@ ORDER BY started_at DESC LIMIT 50", x, y, w, h,
          desc="50 derniers runs de la période. Code de sortie = code de la routine ; Statut = état réel.",
          overrides=[ov("Statut", [{"id": "custom.cellOptions", "value": {"type": "color-background"}},
                                   {"id": "mappings", "value": state_map([("ok", "green"), ("en_cours", "blue"), ("partiel", "orange"), ("interrompu", "red"), ("erreur", "red")])}]),
                     ov("Code de sortie", [{"id": "thresholds", "value": thr(("green", None), ("red", 1))},
                                           {"id": "custom.cellOptions", "value": {"type": "color-text"}}])])

def run_duration(d, x, y, w, h, ssis):
    q = ("SELECT started_at AS time, flow AS metric, duree_ms / 1000.0 AS \"Durée (s)\" " if ssis
         else "SELECT started_at AS time, duree_ms / 1000.0 AS \"Durée (s)\" ")
    ts(d, "Durée des runs (s)", [q + "FROM v_runs WHERE $__timeFilter(started_at) AND duree_ms IS NOT NULL AND @M@ AND @FC@ ORDER BY 1"],
       x, y, w, h, unit="s", desc="Durée de chaque run terminé de la période.")

def anomalies_table(d, x, y, w, h, ssis):
    fl = "flow AS \"Type de CSV\", " if ssis else ""
    table(d, "Anomalies ouvertes",
          f"SELECT detected_at AS \"Détectée\", {fl}rule_name AS \"Règle\", severity AS \"Sévérité\", score AS \"Score\", "
          f"file_name AS \"Fichier\", description AS \"Description\" FROM v_anomalies WHERE @M@ AND @FC@ AND resolved = FALSE "
          f"ORDER BY detected_at DESC LIMIT 20", x, y, w, h,
          desc="20 dernières anomalies non clôturées (indépendant de la période). Le champ file_name est à confirmer dans v_anomalies (voir validation).",
          overrides=[ov("Sévérité", [{"id": "custom.cellOptions", "value": {"type": "color-background"}},
                                     {"id": "mappings", "value": state_map([("low", "blue"), ("medium", "yellow"), ("high", "orange"), ("critical", "red")])}])])

def raw_tables(d, y, ssis, wl=12):
    fl = "flow AS \"Type de CSV\", " if ssis else ""
    table(d, "Dernières erreurs rencontrées",
          f"SELECT event_ts AS \"Date\", {fl}event_type AS \"Événement\", status AS \"Statut\", run_id AS \"Run\", raw::text AS \"Détail (JSON brut)\" "
          f"FROM transfer_events WHERE (status = 'echec' OR event_type = 'file_abandoned') AND $__timeFilter(event_ts) AND @M@ AND @FC@ "
          f"ORDER BY event_ts DESC LIMIT 20", 0, y, wl, 8,
          desc="Échecs et abandons de la période. Le détail est le JSON brut de l'événement : aucun nom de champ n'est supposé.")
    table(d, "Historique récent des opérations",
          f"SELECT event_ts AS \"Date\", {fl}event_type AS \"Événement\", status AS \"Statut\", run_id AS \"Run\", raw::text AS \"Détail (JSON brut)\" "
          f"FROM transfer_events WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ ORDER BY event_ts DESC LIMIT 30", wl, y, 24 - wl, 8,
          desc="30 derniers événements ingérés (toutes natures).")

# ------------------------------------------------------------------ dashboards opérationnels
def build_ops_doc(key):
    f = FLUXES[key]
    d = Dash(f["uid_op"], f"{f['nom']} - Supervision opérationnelle", f["tags"] + ["operationnel"], f["ver"],
             f"Suivi opérationnel des transferts {f['ext']} ({f['titre']}). Flux strict : {f['code']}.", True, False,
             f"flow = '{f['code']}'", "1m")
    kpi_rows(d, False)
    ts(d, "Tentatives par heure", [
        "SELECT $__timeGroupAlias(event_ts, '1h'), count(*) FILTER (WHERE status = 'succes') AS \"Transféré\", "
        "count(*) FILTER (WHERE status = 'ignore') AS \"Déjà présent\", count(*) FILTER (WHERE status = 'echec') AS \"Échec\" "
        "FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1 ORDER BY 1"],
       0, 8, 14, 8, bars=True, stack=True, desc="Tentatives d'envoi par heure et par résultat.")
    text(d, "Lecture et limites des données", f["note"] + NOT_COLLECTED +
         "\n\n*Panneau avec icône d'erreur rouge = source de données non connectée ou requête en erreur. "
         "« N/A » / « Aucune donnée disponible » = connecté mais aucun événement correspondant : ce n'est ni 0 transfert ni 100 % de réussite.*",
         14, 8, 10, 8)
    runs_table(d, 0, 16, 24, 9, False)
    run_duration(d, 0, 25, 12, 8, False)
    anomalies_table(d, 12, 25, 12, 8, False)
    raw_tables(d, 33, False)
    var = [const("mode", "Production", "Mode")]
    return finish(d, var, "now-7d")

def build_ops_ssis():
    flows = fq(SSIS_FLOWS)
    d = Dash("ssis-operationnel", "Exports SSIS - Supervision opérationnelle", ["ssis", "csv", "operationnel"], 10,
             "Suivi et validation des 5 CSV (FOURNISSEURS, OPERATEURS, OA_HEADS, OA_LINES, FACTURES). Aucun PDF ni TIF.",
             True, True, f"flow IN ({flows}) AND flow IN ($type_csv)", "1m")
    kpi_rows(d, True)
    matrix = f"""
WITH f AS (SELECT unnest(ARRAY[{flows}]) AS flow),
ev AS (SELECT flow, event_type, status, event_ts, raw FROM transfer_events
       WHERE mode = '${{mode}}' AND flow IN ({flows}) AND event_ts > now() - interval '${{fenetre_jours}} days'),
la AS (SELECT flow, max(event_ts) AS ts FROM ev GROUP BY flow),
conf AS (SELECT DISTINCT ON (flow) flow, status, event_ts, raw FROM ev
         WHERE event_type = 'file_attempt' AND status IN ('succes','ignore') ORDER BY flow, event_ts DESC),
fail AS (SELECT flow, max(event_ts) AS ts FROM ev WHERE status = 'echec' OR event_type = 'file_abandoned' GROUP BY flow),
run AS (SELECT flow, max(started_at) AS ts FROM v_runs
        WHERE mode = '${{mode}}' AND flow IN ({flows}) AND started_at > now() - interval '${{fenetre_jours}} days' GROUP BY flow),
an AS (SELECT flow, count(*) AS n FROM v_anomalies WHERE mode = '${{mode}}' AND flow IN ({flows}) AND resolved = FALSE GROUP BY flow)
SELECT f.flow AS "Type de CSV",
  CASE WHEN la.ts IS NULL AND run.ts IS NULL THEN 'Inconnu - aucune donnée'
       WHEN fail.ts IS NOT NULL AND (conf.event_ts IS NULL OR fail.ts > conf.event_ts) THEN 'Échec du transfert'
       WHEN conf.event_ts IS NULL THEN 'Aucun transfert confirmé'
       WHEN conf.event_ts < now() - interval '${{seuil_retard_h}} hours' THEN 'En retard'
       WHEN conf.status = 'ignore' THEN 'Présent sur le portail et vérifié'
       ELSE 'Transfert réussi' END AS "État du transfert",
  run.ts AS "Dernier run",
  conf.event_ts AS "Dernière confirmation",
  round((EXTRACT(EPOCH FROM now() - conf.event_ts) / 3600.0)::numeric, 1) AS "Âge (h)",
  fail.ts AS "Dernier échec",
  CASE WHEN conf.raw->>'rows' ~ '^[0-9]+$' THEN (conf.raw->>'rows')::bigint END AS "Lignes",
  CASE WHEN la.ts IS NULL AND run.ts IS NULL THEN NULL ELSE COALESCE(an.n, 0) END AS "Anomalies ouvertes"
FROM f LEFT JOIN la USING (flow) LEFT JOIN conf USING (flow) LEFT JOIN fail USING (flow) LEFT JOIN run USING (flow) LEFT JOIN an USING (flow)
WHERE f.flow IN ($type_csv)
ORDER BY array_position(ARRAY[{flows}], f.flow)"""
    etat = state_map([("Transfert réussi", "green"), ("Présent sur le portail et vérifié", "blue"), ("En retard", "orange"),
                      ("Échec du transfert", "red"), ("Aucun transfert confirmé", "orange"), ("Inconnu - aucune donnée", "text")])
    table(d, "Suivi par type de CSV", matrix, 0, 8, 16, 10,
          desc="Une ligne par CSV, toujours les 5 types. État calculé uniquement à partir des événements réels de la fenêtre (fenetre_jours). Dernier événement = confirmation (succes ou ignore) ou échec/abandon, le plus récent.",
          overrides=[ov("État du transfert", [{"id": "custom.cellOptions", "value": {"type": "color-background"}}, {"id": "mappings", "value": etat}, {"id": "custom.width", "value": 230}]),
                     ov("Âge (h)", [{"id": "thresholds", "value": thr(("green", None), ("orange", 26), ("red", 36))}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}]),
                     ov("Anomalies ouvertes", [{"id": "thresholds", "value": thr(("green", None), ("red", 1))}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}]),
                     ov("Lignes", [{"id": "unit", "value": "locale"}])])
    text(d, "États suivis et limites", """**États distingués**

| État | Source réelle |
|---|---|
| Transfert réussi | tentative `succes` |
| Présent sur le portail et vérifié | tentative `ignore` (identique) |
| Échec du transfert | `echec` ou `file_abandoned` plus récent |
| Anomalie détectée | colonne *Anomalies ouvertes* |
| Inconnu - aucune donnée | aucun événement dans la fenêtre |

**Non disponibles (aucune source aujourd'hui)** : génération SSIS réussie / échouée, « CSV généré mais transfert non confirmé », validation métier du contenu, fichiers détectés / en attente. Aucun état n'est affiché pour eux.

Collecte proposée : un événement `ssis_generation` (flow, statut, lignes, durée) émis par la routine qui lance le package, ou lecture de `SSISDB.catalog.executions`.""", 16, 8, 8, 10)
    ts(d, "Résultat des envois par type de CSV (par heure)", [
        "SELECT DISTINCT ON (date_trunc('hour', event_ts), flow) date_trunc('hour', event_ts) AS time, flow AS metric, "
        "CASE status WHEN 'succes' THEN 1 WHEN 'ignore' THEN 2 WHEN 'echec' THEN 3 END AS value FROM transfer_events "
        "WHERE event_type = 'file_attempt' AND status IN ('succes','ignore','echec') AND $__timeFilter(event_ts) AND @M@ AND @FC@ "
        "ORDER BY date_trunc('hour', event_ts), flow, event_ts DESC"],
       0, 18, 14, 8, ptype="state-timeline", desc="Dernier résultat connu de chaque type de CSV, heure par heure.",
       mappings=[{"type": "value", "options": {"1": {"text": "Transféré", "color": "green", "index": 0},
                                                  "2": {"text": "Déjà présent et vérifié", "color": "blue", "index": 1},
                                                  "3": {"text": "Échec", "color": "red", "index": 2}}}])
    ts(d, "Lignes exportées par type de CSV", [
        "SELECT $__timeGroupAlias(event_ts, '1d'), flow AS metric, SUM(CASE WHEN raw->>'rows' ~ '^[0-9]+$' THEN (raw->>'rows')::bigint END) AS \"Lignes\" "
        "FROM transfer_events WHERE event_type = 'file_attempt' AND status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1, 2 ORDER BY 1"],
       14, 18, 10, 8, unit="locale", bars=True, desc="Lignes (champ rows) des CSV transférés, par jour. Vide si aucun envoi.")
    runs_table(d, 0, 26, 14, 9, True)
    run_duration(d, 14, 26, 10, 9, True)
    anomalies_table(d, 0, 35, 12, 8, True)
    raw_tables(d, 43, True, 12)
    var = [const("mode", "Production", "Mode"),
           const("seuil_retard_h", "26", "Seuil de retard (h)"),
           const("fenetre_jours", "30", "Fenêtre d'état (jours)"),
           custom("type_csv", "Type de CSV", [(f, f) for f in SSIS_FLOWS], multi=True, include_all=True)]
    return finish(d, var, "now-7d")

# ------------------------------------------------------------------ dashboards historiques
G = "date_trunc('${granularite}', {c} AT TIME ZONE '${fuseau}') AT TIME ZONE '${fuseau}'"
STATUT = "status ~ '^(${statut:pipe})$'"
ETAT = "etat ~ '^(${etat:pipe})$'"

def hist(d, ssis):
    fl_sel = "flow AS \"Type de CSV\", " if ssis else ""
    gA = G.replace("{c}", "event_ts")
    gR = G.replace("{c}", "started_at")
    gD = G.replace("{c}", "detected_at")
    ok = "status IN ('succes','ignore')"
    # --- KPI
    rate = lambda n, d_: f"round(100.0 * {n} / NULLIF({d_}, 0), 1)"
    stat(d, "Runs", "SELECT NULLIF(count(*), 0) AS n FROM v_runs_etat WHERE $__timeFilter(started_at) AND @M@ AND @FC@", 0, 0, 4,
         desc="Nombre de runs sur la période.")
    stat(d, "Taux de réussite des runs",
         "SELECT " + rate("count(*) FILTER (WHERE etat = 'ok')", "count(*) FILTER (WHERE etat <> 'en_cours')") +
         " AS \"%\" FROM v_runs_etat WHERE $__timeFilter(started_at) AND @M@ AND @FC@", 4, 0, 4, unit="percent",
         thresholds=thr(("red", None), ("orange", 90), ("green", 98)), desc="Runs ok / runs terminés. N/A si aucun run terminé : jamais 100 % par défaut.")
    stat(d, "Taux de réussite des tentatives",
         "SELECT " + rate(f"count(*) FILTER (WHERE {ok})", "count(*)") + " AS \"%\" FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND @FC@",
         8, 0, 4, unit="percent", thresholds=thr(("red", None), ("orange", 90), ("green", 98)),
         desc="(succes + ignore) / toutes les tentatives de la période.")
    cnt = lambda cond: ("SELECT CASE WHEN count(*) = 0 THEN NULL ELSE count(*) FILTER (WHERE " + cond + ") END AS n "
                        "FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND @FC@")
    stat(d, "Fichiers transférés", cnt("status = 'succes'"), 12, 0, 4, thresholds=thr(("green", None)))
    stat(d, "Réussis après reprise", cnt("status = 'succes' AND attempt::int > 1"), 16, 0, 4, thresholds=thr(("blue", None)),
         desc="Fichiers envoyés avec succès à partir de la 2e tentative.")
    stat(d, "Fichiers abandonnés",
         "SELECT CASE WHEN count(*) = 0 THEN NULL ELSE count(*) FILTER (WHERE event_type = 'file_abandoned') END AS n FROM transfer_events "
         "WHERE $__timeFilter(event_ts) AND @M@ AND @FC@", 20, 0, 4, thresholds=FAIL)
    # --- volumes
    if ssis:
        ts(d, "Fichiers transférés ou confirmés par ${granularite} et par type", [
            f"SELECT {gA} AS time, flow AS metric, count(*) FILTER (WHERE {ok}) AS value FROM v_file_attempts "
            f"WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ AND {STATUT} GROUP BY 1, 2 ORDER BY 1"],
           0, 4, 12, 8, bars=True, stack=True, desc="Volume par type de CSV (succes + ignore). Granularité réglée par la variable.")
        ts(d, "Lignes exportées par ${granularite} et par type", [
            f"SELECT {gA} AS time, flow AS metric, SUM(CASE WHEN raw->>'rows' ~ '^[0-9]+$' THEN (raw->>'rows')::bigint END) AS value "
            f"FROM transfer_events WHERE event_type = 'file_attempt' AND status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1, 2 ORDER BY 1"],
           12, 4, 12, 8, unit="locale", bars=True, desc="Somme du champ rows des CSV transférés.")
    else:
        ts(d, "Fichiers par ${granularite} et par résultat", [
            f"SELECT {gA} AS time, count(*) FILTER (WHERE status = 'succes') AS \"Transférés\", count(*) FILTER (WHERE status = 'ignore') AS \"Déjà présents\", "
            f"count(*) FILTER (WHERE status = 'echec') AS \"Tentatives en échec\" FROM v_file_attempts WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ AND {STATUT} GROUP BY 1 ORDER BY 1"],
           0, 4, 24, 8, bars=True, stack=True, desc="Volumes par jour, semaine ou mois (variable Granularité).")
    # --- taux / runs
    if ssis:
        ts(d, "Taux de réussite des tentatives par ${granularite} (%)", [
            f"SELECT {gA} AS time, flow AS metric, {rate(f'count(*) FILTER (WHERE {ok})', 'count(*)')} AS value FROM v_file_attempts "
            f"WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1, 2 ORDER BY 1"], 0, 12, 12, 8, unit="percent", minv=0, maxv=100,
           desc="Valeur absente (et non 0 ou 100) quand il n'y a aucune tentative.")
    else:
        ts(d, "Taux de réussite des tentatives par ${granularite} (%)", [
            f"SELECT {gA} AS time, {rate(f'count(*) FILTER (WHERE {ok})', 'count(*)')} AS \"Taux de réussite (%)\" FROM v_file_attempts "
            f"WHERE $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1 ORDER BY 1"], 0, 12, 12, 8, unit="percent", minv=0, maxv=100,
           desc="Valeur absente (et non 0 ou 100) quand il n'y a aucune tentative.")
    ts(d, "Runs par ${granularite} et par statut", [
        f"SELECT {gR} AS time, count(*) FILTER (WHERE etat = 'ok') AS \"ok\", count(*) FILTER (WHERE etat = 'partiel') AS \"partiel\", "
        f"count(*) FILTER (WHERE etat = 'interrompu') AS \"interrompu\", count(*) FILTER (WHERE etat = 'erreur') AS \"erreur\" "
        f"FROM v_runs_etat WHERE $__timeFilter(started_at) AND @M@ AND @FC@ AND {ETAT} GROUP BY 1 ORDER BY 1"],
       12, 12, 12, 8, bars=True, stack=True, desc="Un run planté (aucun run_end) est compté en « interrompu ».")
    # --- durées
    if ssis:
        ts(d, "Durée moyenne d'un run par ${granularite} et par type (s)", [
            f"SELECT {gR} AS time, flow AS metric, round((avg(duree_ms) / 1000.0)::numeric, 2) AS value FROM v_runs "
            f"WHERE $__timeFilter(started_at) AND status = 'ok' AND @M@ AND @FC@ GROUP BY 1, 2 ORDER BY 1"], 0, 20, 12, 8, unit="s")
        ts(d, "Durée moyenne d'un envoi réussi par ${granularite} (s)", [
            f"SELECT {gA} AS time, round((avg(attempt_duration_ms) / 1000.0)::numeric, 2) AS \"Durée moyenne (s)\" FROM v_file_attempts "
            f"WHERE status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1 ORDER BY 1"], 12, 20, 12, 8, unit="s",
           desc="Tous types de CSV confondus.")
    else:
        ts(d, "Durées moyennes par ${granularite} (s)", [
            f"SELECT {gR} AS time, round((avg(duree_ms) / 1000.0)::numeric, 2) AS \"Durée moyenne d'un run (s)\" FROM v_runs "
            f"WHERE $__timeFilter(started_at) AND status = 'ok' AND @M@ AND @FC@ GROUP BY 1 ORDER BY 1",
            f"SELECT {gA} AS time, round((avg(attempt_duration_ms) / 1000.0)::numeric, 2) AS \"Durée moyenne d'un envoi réussi (s)\" FROM v_file_attempts "
            f"WHERE status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY 1 ORDER BY 1"], 0, 20, 12, 8, unit="s")
    # --- comparaison des périodes
    cmp_ov = [ov("Écart", [{"id": "custom.cellOptions", "value": {"type": "color-text"}}])]
    if ssis:
        sql = f"""
WITH q AS (SELECT $__timeFrom()::timestamptz AS t0, $__timeTo()::timestamptz AS t1, $__timeFrom()::timestamptz - ($__timeTo()::timestamptz - $__timeFrom()::timestamptz) AS tp)
SELECT flow AS "Type de CSV",
  NULLIF(count(*) FILTER (WHERE event_ts >= q.t0), 0) AS "Tentatives (période)",
  NULLIF(count(*) FILTER (WHERE event_ts < q.t0), 0) AS "Tentatives (précédente)",
  round(100.0 * count(*) FILTER (WHERE event_ts >= q.t0 AND status = 'echec') / NULLIF(count(*) FILTER (WHERE event_ts >= q.t0), 0), 1) AS "Échec % (période)",
  round(100.0 * count(*) FILTER (WHERE event_ts < q.t0 AND status = 'echec') / NULLIF(count(*) FILTER (WHERE event_ts < q.t0), 0), 1) AS "Échec % (précédente)"
FROM v_file_attempts, q WHERE @M@ AND @FC@ AND event_ts >= q.tp AND event_ts < q.t1 GROUP BY flow ORDER BY flow"""
    else:
        sql = f"""
WITH q AS (SELECT $__timeFrom()::timestamptz AS t0, $__timeTo()::timestamptz AS t1, $__timeFrom()::timestamptz - ($__timeTo()::timestamptz - $__timeFrom()::timestamptz) AS tp),
a AS (SELECT count(*) FILTER (WHERE event_ts >= q.t0) AS n_c, count(*) FILTER (WHERE event_ts < q.t0) AS n_p,
  count(*) FILTER (WHERE event_ts >= q.t0 AND status = 'succes') AS s_c, count(*) FILTER (WHERE event_ts < q.t0 AND status = 'succes') AS s_p,
  count(*) FILTER (WHERE event_ts >= q.t0 AND status = 'echec') AS e_c, count(*) FILTER (WHERE event_ts < q.t0 AND status = 'echec') AS e_p
  FROM v_file_attempts, q WHERE @M@ AND @FC@ AND event_ts >= q.tp AND event_ts < q.t1),
r AS (SELECT count(*) FILTER (WHERE started_at >= q.t0) AS r_c, count(*) FILTER (WHERE started_at < q.t0) AS r_p,
  count(*) FILTER (WHERE started_at >= q.t0 AND etat NOT IN ('ok','en_cours')) AS k_c, count(*) FILTER (WHERE started_at < q.t0 AND etat NOT IN ('ok','en_cours')) AS k_p
  FROM v_runs_etat, q WHERE @M@ AND @FC@ AND started_at >= q.tp AND started_at < q.t1)
SELECT v.i AS "Indicateur", v.c AS "Période sélectionnée", v.p AS "Période précédente", v.c - v.p AS "Écart"
FROM a, r, LATERAL (VALUES
  ('Runs', NULLIF(r.r_c, 0)::numeric, NULLIF(r.r_p, 0)::numeric),
  ('Runs non ok', CASE WHEN r.r_c = 0 THEN NULL ELSE r.k_c END::numeric, CASE WHEN r.r_p = 0 THEN NULL ELSE r.k_p END::numeric),
  ('Tentatives', NULLIF(a.n_c, 0)::numeric, NULLIF(a.n_p, 0)::numeric),
  ('Fichiers transférés', CASE WHEN a.n_c = 0 THEN NULL ELSE a.s_c END::numeric, CASE WHEN a.n_p = 0 THEN NULL ELSE a.s_p END::numeric),
  ('Tentatives en échec', CASE WHEN a.n_c = 0 THEN NULL ELSE a.e_c END::numeric, CASE WHEN a.n_p = 0 THEN NULL ELSE a.e_p END::numeric),
  ('Taux d''échec des tentatives (%)', round(100.0 * a.e_c / NULLIF(a.n_c, 0), 1), round(100.0 * a.e_p / NULLIF(a.n_p, 0), 1))
) AS v(i, c, p)
WHERE (a.n_c + a.n_p + r.r_c + r.r_p) > 0"""
    table(d, "Comparaison avec la période précédente", sql, 0, 28, 12, 8,
          desc="La période précédente a la même durée que celle du sélecteur de temps, juste avant. Vide si la base ne contient rien sur ces deux périodes.",
          overrides=cmp_ov)
    # --- interruptions
    fl_i = ", flow" if ssis else ""
    table(d, "Interruptions détectées (silences entre deux runs)",
          f"SELECT prev_ts AS \"Dernière exécution avant\", started_at AS \"Reprise\", {'flow AS \"Type de CSV\", ' if ssis else ''}"
          f"round((EXTRACT(EPOCH FROM started_at - prev_ts) / 3600.0)::numeric, 1) AS \"Interruption (h)\" FROM "
          f"(SELECT started_at, flow, lag(started_at) OVER (PARTITION BY flow ORDER BY started_at) AS prev_ts FROM v_runs "
          f"WHERE $__timeFilter(started_at) AND @M@ AND @FC@) t WHERE prev_ts IS NOT NULL "
          f"AND started_at - prev_ts > interval '${{seuil_interruption_h}} hours' ORDER BY started_at DESC LIMIT 50", 12, 28, 12, 8,
          desc="Écarts entre deux runs consécutifs supérieurs au seuil (variable seuil_interruption_h, alignée sur les alertes de silence : 36 h).",
          overrides=[ov("Interruption (h)", [{"id": "thresholds", "value": thr(("orange", None), ("red", 72))}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}])])
    # --- anomalies
    table(d, "Anomalies récurrentes (par règle)",
          f"SELECT {'flow AS \"Type de CSV\", ' if ssis else ''}rule_name AS \"Règle\", mode() WITHIN GROUP (ORDER BY severity) AS \"Sévérité fréquente\", "
          f"count(*) AS \"Occurrences\", count(*) FILTER (WHERE resolved = FALSE) AS \"Ouvertes\", min(detected_at) AS \"Première\", max(detected_at) AS \"Dernière\" "
          f"FROM v_anomalies WHERE $__timeFilter(detected_at) AND @M@ AND @FC@ GROUP BY {'flow, ' if ssis else ''}rule_name HAVING count(*) >= 2 "
          f"ORDER BY \"Occurrences\" DESC LIMIT 20", 0, 36, 12, 8, desc="Règles déclenchées au moins deux fois sur la période.")
    ts(d, "Anomalies par ${granularite} et par gravité", [
        f"SELECT {gD} AS time, severity AS metric, count(*) AS value FROM v_anomalies WHERE $__timeFilter(detected_at) AND @M@ AND @FC@ GROUP BY 1, 2 ORDER BY 1"],
       12, 36, 12, 8, bars=True, stack=True)
    # --- reprises
    barchart(d, "Tentatives nécessaires par fichier envoyé avec succès",
             "SELECT attempt::text AS \"Tentatives\", count(*) AS \"Fichiers\" FROM v_file_attempts WHERE status = 'succes' AND $__timeFilter(event_ts) AND @M@ AND @FC@ GROUP BY attempt ORDER BY attempt",
             0, 44, 8, 8, desc="1 = envoyé du premier coup ; au-delà = reprise après erreur.")
    table(d, "Runs (filtrés par statut)",
          f"SELECT started_at AS \"Début\", {fl_sel}etat AS \"Statut\", exit_code AS \"Code de sortie\", fichiers_ok AS \"Fichiers OK\", fichiers_ko AS \"Échecs\", "
          f"round((duree_ms / 1000.0)::numeric, 1) AS \"Durée (s)\" FROM v_runs_etat WHERE $__timeFilter(started_at) AND @M@ AND @FC@ AND {ETAT} ORDER BY started_at DESC LIMIT 100",
          8, 44, 16, 8, desc="Historique des 100 derniers runs correspondant au filtre Statut du run.",
          overrides=[ov("Statut", [{"id": "custom.cellOptions", "value": {"type": "color-background"}},
                                   {"id": "mappings", "value": state_map([("ok", "green"), ("en_cours", "blue"), ("partiel", "orange"), ("interrompu", "red"), ("erreur", "red")])}])])
    table(d, "Journal des envois (filtrable)",
          f"SELECT event_ts AS \"Date\", {fl_sel}status AS \"Statut\", run_id AS \"Run\", raw::text AS \"Détail (JSON brut)\" FROM transfer_events "
          f"WHERE event_type = 'file_attempt' AND $__timeFilter(event_ts) AND @M@ AND @FC@ AND {STATUT} "
          f"AND raw::text ILIKE '%' || ${{recherche_fichier:sqlstring}} || '%' ORDER BY event_ts DESC LIMIT 100", 0, 52, 24, 9,
          desc="Une ligne par tentative. La recherche texte porte sur tout le JSON de l'événement : aucun nom de champ n'est supposé.",
          overrides=[ov("Statut", [{"id": "custom.cellOptions", "value": {"type": "color-background"}},
                                   {"id": "mappings", "value": state_map([("succes", "green"), ("ignore", "blue"), ("echec", "red")])}])])

HIST_VARS = lambda: [
    const("mode", "Production", "Mode"), const("fuseau", "Africa/Douala", "Fuseau"), const("seuil_interruption_h", "36", "Seuil d'interruption (h)"),
    custom("granularite", "Granularité", [("Jour", "day"), ("Semaine", "week"), ("Mois", "month")], default="day"),
    custom("statut", "Statut du fichier", [("Transféré", "succes"), ("Déjà présent", "ignore"), ("Échec", "echec")], multi=True, include_all=True, all_value=".*"),
    custom("etat", "Statut du run", [("ok", "ok"), ("partiel", "partiel"), ("interrompu", "interrompu"), ("erreur", "erreur"), ("en cours", "en_cours")], multi=True, include_all=True, all_value=".*"),
    textbox("recherche_fichier", "Nom du fichier (texte)")]

def build_hist_doc(key):
    f = FLUXES[key]
    d = Dash(f["uid_hi"], f"{f['nom']} - Analyse historique", f["tags"] + ["historique"], f["ver"],
             f"Historique des transferts {f['ext']} ({f['titre']}). Flux strict : {f['code']}.", False, False, f"flow = '{f['code']}'", "")
    hist(d, False)
    return finish(d, HIST_VARS(), "now-90d")

def build_hist_ssis():
    d = Dash("ssis-historique", "Exports SSIS - Analyse historique", ["ssis", "csv", "historique"], 10,
             "Historique et analyse des 5 CSV (FOURNISSEURS, OPERATEURS, OA_HEADS, OA_LINES, FACTURES). Aucun PDF ni TIF.",
             False, True, f"flow IN ({fq(SSIS_FLOWS)}) AND flow IN ($type_csv)", "")
    hist(d, True)
    v = HIST_VARS() + [custom("type_csv", "Type de CSV", [(f, f) for f in SSIS_FLOWS], multi=True, include_all=True)]
    return finish(d, v, "now-90d")

def main():
    docs = {f"{FLUXES[k]['uid_op']}.json": build_ops_doc(k) for k in FLUXES}
    docs.update({f"{FLUXES[k]['uid_hi']}.json": build_hist_doc(k) for k in FLUXES})
    docs["ssis-operationnel.json"] = build_ops_ssis()
    docs["ssis-historique.json"] = build_hist_ssis()
    OUT.mkdir(parents=True, exist_ok=True)
    for name, doc in docs.items():
        (OUT / name).write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"{name}: {len(doc['panels'])} panneaux")

if __name__ == "__main__":
    main()