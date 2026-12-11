"""
refonte_dashboards.py : met les 7 tableaux de bord Grafana en conformité avec le vocabulaire des flux.

Ce que fait le script, dashboard par dashboard :
  1. variable « mode » : valeur par défaut = Production (au lieu de Synthetique) ;
  2. requêtes SQL des panneaux : remplacées par les versions de ce fichier (filtres de flux, NULL, fuseau) ;
  3. panneaux dont le titre annonce une durée (« 7j », « 30j »...) : durée imposée au panneau (timeFrom),
     pour que le titre dise la vérité quel que soit l'intervalle de temps du tableau de bord ;
  4. deux défauts cosmétiques : unité de date invalide et espaces parasites dans les étiquettes.

Conventions appliquées à TOUTES les requêtes
  C1  Mode        : « mode IN ($mode) » partout.
  C2  Flux        : les quatre flux ne se mélangent pas.
                    RF (PDF) | OA_PDF (PDF) | FACTURES_PHYSIQUES (TIF) | exports SSIS CSV (5 flux).
                    Quand un panneau couvre plusieurs flux, ils restent distinguables (colonne ou série par flux).
                    Les volumes de lignes (raw->>'rows') n'existent que pour les CSV : ces panneaux restent SSIS.
  C3  Statut      : on lit v_runs_etat.etat (migration 015), jamais « status != 'ok' » :
                    un run planté a un status NULL et n'était compté nulle part.
  C4  Jours       : découpés à l'heure de Douala (UTC+1), pas en UTC.
  C5  Cast        : (raw->>'rows') n'est converti en nombre que s'il est numérique (regex), pour ne jamais
                    faire échouer tout le panneau à cause d'une valeur isolée.

Utilisation (depuis la racine du projet) :
    python scripts/tools/refonte_dashboards.py --check       liste ce qui serait modifié, n'écrit rien
    python scripts/tools/refonte_dashboards.py               applique (les fichiers JSON sont réécrits)
    python scripts/tools/refonte_dashboards.py --dir autre/dossier

Codes de sortie : 0 conforme / appliqué | 1 --check : des modifications restent à faire | 2 erreur
(dont : un panneau attendu est introuvable, par exemple parce que son titre a changé).
"""
import argparse
import json
import re
import sys
from pathlib import Path

DEFAULT_DIR = Path(__file__).resolve().parents[2] / "grafana" / "dashboards"
TARGET_MODE = "Production"

# Filtres de flux réutilisés dans les requêtes (jamais de flux « fourre-tout »)
OA_FLOWS = "'OA_HEADS', 'OA_LINES', 'OA_PDF'"
FACT_FLOWS = "'FACTURES', 'FACTURES_PHYSIQUES'"

# Jour / mois découpés à Douala (C4) : timestamptz -> heure locale -> minuit local -> timestamptz
def douala(unit, column):
    return f"date_trunc('{unit}', {column} AT TIME ZONE 'Africa/Douala') AT TIME ZONE 'Africa/Douala'"

# ---------------------------------------------------------------------------------------------------------------
# REQUÊTES PAR PANNEAU : { uid du dashboard : { titre du panneau : requête } }
# ---------------------------------------------------------------------------------------------------------------
SQL = {}

# ======================================================= FACTURES - Vue opérationnelle
SQL["eg19fyk2h04jkf"] = {
    "Dernières anomalies": f"""
-- Dernières anomalies ouvertes des deux flux Factures (colonne Flux pour les distinguer)
SELECT detected_at AS "Date", flow AS "Flux", rule_name AS "Règle", severity AS "Sévérité",
       score AS "Score", description AS "Description"
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND resolved = FALSE
ORDER BY detected_at DESC
LIMIT 20""",

    "Anomalies par sévérité (30j)": f"""
-- Anomalies par jour (heure de Douala) et par gravité, flux Factures confondus
SELECT {douala('day', 'detected_at')} AS time, severity, COUNT(*) AS nb
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND detected_at > NOW() - INTERVAL '30 days'
GROUP BY 1, 2
ORDER BY 1""",

    "Évolution des runs (7j)": f"""
-- Runs par heure, une série par flux et par résultat. CSV = exports SSIS, TIF = documents.
-- « KO » = tout run qui n'est ni ok ni en cours (inclut les runs plantés) ; les runs en cours ne sont pas comptés.
SELECT date_trunc('hour', started_at) AS time,
       COUNT(*) FILTER (WHERE flow = 'FACTURES'           AND etat = 'ok')                         AS "CSV - OK",
       COUNT(*) FILTER (WHERE flow = 'FACTURES'           AND etat NOT IN ('ok', 'en_cours'))      AS "CSV - KO",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat = 'ok')                         AS "TIF - OK",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat NOT IN ('ok', 'en_cours'))      AS "TIF - KO"
FROM v_runs_etat
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND $__timeFilter(started_at)
GROUP BY 1
ORDER BY 1""",

    "Anomalies actives": f"""
-- Anomalies non clôturées, flux Factures confondus
SELECT COUNT(*) AS nb_anomalies
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND resolved = FALSE""",

    "Taux d'échec (7j)": f"""
-- Taux d'échec des runs sur 7 jours, un chiffre par flux (NULL = aucun run terminé : « No data », pas 0 %)
SELECT
  ROUND(100.0 * COUNT(*) FILTER (WHERE flow = 'FACTURES' AND etat NOT IN ('ok', 'en_cours'))
        / NULLIF(COUNT(*) FILTER (WHERE flow = 'FACTURES' AND etat <> 'en_cours'), 0), 2)           AS "CSV (%)",
  ROUND(100.0 * COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat NOT IN ('ok', 'en_cours'))
        / NULLIF(COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat <> 'en_cours'), 0), 2) AS "TIF (%)"
FROM v_runs_etat
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND started_at > NOW() - INTERVAL '7 days'""",

    "Runs (24h)": f"""
-- Nombre de runs sur 24 h, un chiffre par flux
SELECT COUNT(*) FILTER (WHERE flow = 'FACTURES')           AS "CSV (SSIS)",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES') AS "TIF (documents)"
FROM v_runs
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND started_at > NOW() - INTERVAL '24 hours'""",
}

# ======================================================= FACTURES - Vue historique
SQL["dg19kpcf64tfke"] = {
    "Anomalies par mois (12 mois)": f"""
-- Anomalies par mois (heure de Douala) et par gravité, flux Factures confondus
SELECT {douala('month', 'detected_at')} AS time, severity, COUNT(*) AS nb
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND detected_at > NOW() - INTERVAL '12 months'
GROUP BY 1, 2
ORDER BY 1""",

    "Total runs (90j)": f"""
-- Nombre de runs sur 90 jours, un chiffre par flux
SELECT COUNT(*) FILTER (WHERE flow = 'FACTURES')           AS "CSV (SSIS)",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES') AS "TIF (documents)"
FROM v_runs
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND started_at > NOW() - INTERVAL '90 days'""",

    "Volume moyen de lignes": """
-- Volume = lignes du CSV : il n'existe que pour le flux SSIS FACTURES (les TIF n'ont pas de lignes)
SELECT ROUND(AVG((raw->>'rows')::numeric))::bigint AS volume_moyen
FROM transfer_events
WHERE event_type = 'file_attempt'
  AND status = 'succes'
  AND mode IN ($mode)
  AND flow = 'FACTURES'
  AND raw->>'rows' ~ '^[0-9]+$'
  AND event_ts > NOW() - INTERVAL '90 days'""",

    "Tendance des runs (90j)": f"""
-- Runs par jour (heure de Douala), une série par flux et par résultat
SELECT {douala('day', 'started_at')} AS time,
       COUNT(*) FILTER (WHERE flow = 'FACTURES'           AND etat = 'ok')                    AS "CSV - OK",
       COUNT(*) FILTER (WHERE flow = 'FACTURES'           AND etat NOT IN ('ok', 'en_cours')) AS "CSV - KO",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat = 'ok')                    AS "TIF - OK",
       COUNT(*) FILTER (WHERE flow = 'FACTURES_PHYSIQUES' AND etat NOT IN ('ok', 'en_cours')) AS "TIF - KO"
FROM v_runs_etat
WHERE mode IN ($mode)
  AND flow IN ({FACT_FLOWS})
  AND $__timeFilter(started_at)
GROUP BY 1
ORDER BY 1""",
}

# ======================================================= OA - Vue opérationnelle
SQL["cg19lh4eis4jka"] = {
    "Dernières anomalies OA": f"""
-- Dernières anomalies ouvertes : exports SSIS (OA_HEADS, OA_LINES) et documents PDF (OA_PDF)
SELECT detected_at AS "Date", flow AS "Flux", rule_name AS "Règle", severity AS "Severite", description AS "Description"
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({OA_FLOWS})
  AND resolved = FALSE
ORDER BY detected_at DESC
LIMIT 20""",

    "Santé OA": f"""
-- Une ligne par flux OA (vue v_flow_health)
SELECT flow AS "Flux",
       runs_7d AS "Runs (7j)",
       runs_not_ok_7d AS "Échecs (7j)",
       anomalies_open AS "Anomalies actives",
       anomalies_open_high AS "Anomalies graves"
FROM v_flow_health
WHERE mode IN ($mode)
  AND flow IN ({OA_FLOWS})
ORDER BY flow""",

    "Runs OA (7j)": f"""
-- Runs par heure et par flux OA
SELECT date_trunc('hour', started_at) AS time, flow, COUNT(*) AS nb
FROM v_runs
WHERE mode IN ($mode)
  AND flow IN ({OA_FLOWS})
  AND $__timeFilter(started_at)
GROUP BY 1, 2
ORDER BY 1""",

    "Volume exporté OA (30j)": f"""
-- Volume moyen de lignes par jour : exports SSIS uniquement (les PDF n'ont pas de lignes)
SELECT {douala('day', 'event_ts')} AS time, flow,
       AVG((raw->>'rows')::numeric)::bigint AS volume_moyen
FROM transfer_events
WHERE event_type = 'file_attempt'
  AND status = 'succes'
  AND mode IN ($mode)
  AND flow IN ('OA_HEADS', 'OA_LINES')
  AND raw->>'rows' ~ '^[0-9]+$'
  AND $__timeFilter(event_ts)
GROUP BY 1, 2
ORDER BY 1""",
}

# ======================================================= OA - Vue historique
SQL["ag19mq7qaql8gf"] = {
    "Anomalies par mois": f"""
-- Anomalies par mois (heure de Douala), par flux et par gravité
SELECT {douala('month', 'detected_at')} AS time, flow, severity, COUNT(*) AS nb
FROM v_anomalies
WHERE mode IN ($mode)
  AND flow IN ({OA_FLOWS})
  AND detected_at > NOW() - INTERVAL '12 months'
GROUP BY 1, 2, 3
ORDER BY 1""",

    "Volume moyen par flux": """
-- Volume moyen de lignes par mois : exports SSIS uniquement
SELECT date_trunc('month', event_ts AT TIME ZONE 'Africa/Douala') AT TIME ZONE 'Africa/Douala' AS time, flow,
       AVG((raw->>'rows')::numeric)::bigint AS volume_moyen
FROM transfer_events
WHERE event_type = 'file_attempt'
  AND status = 'succes'
  AND mode IN ($mode)
  AND flow IN ('OA_HEADS', 'OA_LINES')
  AND raw->>'rows' ~ '^[0-9]+$'
  AND event_ts > NOW() - INTERVAL '90 days'
GROUP BY 1, 2
ORDER BY 1""",

    "Total runs OA (90j)": f"""
-- Nombre de runs sur 90 jours, un chiffre par flux OA
SELECT flow, COUNT(*) AS total_runs
FROM v_runs
WHERE mode IN ($mode)
  AND flow IN ({OA_FLOWS})
  AND started_at > NOW() - INTERVAL '90 days'
GROUP BY flow""",
}

# ======================================================= Référentiels (FOURNISSEURS, OPERATEURS : SSIS uniquement)
SQL["bg30pbuk1aj28a"] = {
    "Échecs sur 30 jours": """
-- Échecs par flux. « Échec » = tout run qui n'est ni ok ni en cours (inclut les runs plantés).
SELECT CASE flow WHEN 'FOURNISSEURS' THEN 'Fournisseurs' ELSE 'Opérateurs' END AS "Flux",
       COUNT(*) FILTER (WHERE etat <> 'en_cours') AS "Exécutions",
       COUNT(*) FILTER (WHERE etat NOT IN ('ok', 'en_cours')) AS "Échecs",
       ROUND(100.0 * COUNT(*) FILTER (WHERE etat NOT IN ('ok', 'en_cours'))
             / NULLIF(COUNT(*) FILTER (WHERE etat <> 'en_cours'), 0), 2) AS "Taux d'échec (%)",
       MAX(started_at) FILTER (WHERE etat NOT IN ('ok', 'en_cours')) AS "Dernier échec"
FROM v_runs_etat
WHERE mode IN ($mode)
  AND flow IN ('FOURNISSEURS', 'OPERATEURS')
  AND $__timeFilter(started_at)
GROUP BY flow
ORDER BY flow""",
}

# ======================================================= RF - Vue opérationnelle (tout est borné à flow = 'RF')
SQL["rf-operationnel"] = {
    "Runs": """
-- Nombre de runs RF sur l'intervalle (avant : tous flux confondus)
SELECT count(*) AS runs
FROM v_runs
WHERE $__timeFilter(started_at)
  AND mode IN ($mode)
  AND flow = 'RF'""",

    "Runs reussis (%)": """
-- Part des runs RF terminés avec le statut ok (les runs en cours ne comptent ni au numérateur ni au dénominateur)
SELECT 100.0 * count(*) FILTER (WHERE etat = 'ok')
       / NULLIF(count(*) FILTER (WHERE etat <> 'en_cours'), 0) AS "pct"
FROM v_runs_etat
WHERE $__timeFilter(started_at)
  AND mode IN ($mode)
  AND flow = 'RF'""",

    "Echec par tentative (%)": """
-- Indicateur clé du cahier des charges (référence avant corrections : 52,8 %). Borné à RF.
SELECT 100.0 * count(*) FILTER (WHERE status = 'echec') / NULLIF(count(*), 0) AS pct
FROM v_file_attempts
WHERE $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'""",

    "Fichiers abandonnes": """
-- Fichiers RF non envoyés après le nombre maximal de tentatives
SELECT count(*) AS abandons
FROM transfer_events
WHERE event_type = 'file_abandoned'
  AND $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'""",

    "Runs en erreur / interrompus": """
-- Erreur générale, arrêt anticipé, ou run planté (aucun run_end depuis plus de 6 h)
SELECT count(*) AS "runs"
FROM v_runs_etat
WHERE $__timeFilter(started_at)
  AND etat IN ('erreur', 'interrompu')
  AND mode IN ($mode)
  AND flow = 'RF'""",

    "Derniers runs": """
-- Les 50 derniers runs RF ; « statut » = statut réel (un run planté apparaît en « interrompu »)
SELECT started_at AS "debut", mode, etat AS "statut", exit_code AS "code",
       fichiers_ok AS "fichiers_ok", fichiers_ko AS "echecs", round(duree_ms / 1000.0, 1) AS "duree_s"
FROM v_runs_etat
WHERE $__timeFilter(started_at)
  AND mode IN ($mode)
  AND flow = 'RF'
ORDER BY started_at DESC
LIMIT 50""",

    "Tentatives par heure": """
-- Tentatives RF par heure, succès / échecs
SELECT $__timeGroupAlias(event_ts, '1h'),
       count(*) FILTER (WHERE status = 'succes') AS succes,
       count(*) FILTER (WHERE status = 'echec')  AS echec
FROM v_file_attempts
WHERE $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY 1
ORDER BY 1""",

    "Tentatives necessaires par fichier": """
-- Combien de tentatives pour chaque fichier RF envoyé avec succès (1 = du premier coup)
SELECT attempt::text AS tentatives, count(*) AS fichiers
FROM v_file_attempts
WHERE status = 'succes'
  AND $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY attempt
ORDER BY attempt""",
}

# ======================================================= RF - Vue historique
SQL["rf-historique"] = {
    "Taux d'echec par tentative (par jour)": """
-- Taux d'échec par jour (jours découpés en UTC par la macro Grafana). Borné à RF.
SELECT $__timeGroupAlias(event_ts, '1d'),
       100.0 * count(*) FILTER (WHERE status = 'echec') / NULLIF(count(*), 0) AS taux_echec_pct
FROM v_file_attempts
WHERE $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY 1
ORDER BY 1""",

    "Fichiers envoyes avec succes (par jour)": """
-- Fichiers RF envoyés avec succès par jour
SELECT $__timeGroupAlias(event_ts, '1d'), count(*) AS fichiers
FROM v_file_attempts
WHERE status = 'succes'
  AND $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY 1
ORDER BY 1""",

    "Runs par statut (par jour)": """
-- Runs RF par jour et par statut réel (un run planté est compté en « interrompu »)
SELECT $__timeGroupAlias(started_at, '1d'),
       count(*) FILTER (WHERE etat = 'ok')         AS "ok",
       count(*) FILTER (WHERE etat = 'partiel')    AS "partiel",
       count(*) FILTER (WHERE etat = 'interrompu') AS "interrompu",
       count(*) FILTER (WHERE etat = 'erreur')     AS "erreur"
FROM v_runs_etat
WHERE $__timeFilter(started_at)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY 1
ORDER BY 1""",

    "Duree moyenne d'un envoi reussi (ms, par jour)": """
-- Durée moyenne d'un envoi RF réussi, par jour
SELECT $__timeGroupAlias(event_ts, '1d'), avg(attempt_duration_ms) AS duree_ms
FROM v_file_attempts
WHERE status = 'succes'
  AND $__timeFilter(event_ts)
  AND mode IN ($mode)
  AND flow = 'RF'
GROUP BY 1
ORDER BY 1""",
}

# Panneaux dont le titre annonce une durée : on impose cette durée au panneau (« Relative time »).
# Sans cela, un panneau intitulé « 7j » affiche 90 jours quand le tableau de bord est réglé sur 90 jours.
TIME_FROM = {
    ("eg19fyk2h04jkf", "Évolution des runs (7j)"): "7d",
    ("dg19kpcf64tfke", "Tendance des runs (90j)"): "90d",
    ("cg19lh4eis4jka", "Runs OA (7j)"): "7d",
    ("cg19lh4eis4jka", "Volume exporté OA (30j)"): "30d",
    ("bg30pbuk1aj28a", "Échecs sur 30 jours"): "30d",
    ("bg30pbuk1aj28a", "État des 7 derniers jours"): "7d",
}

INVALID_UNIT = "Date & time > Datetime default"      # libellé de l'interface collé par erreur à la place de l'identifiant
VALID_UNIT = "dateTimeAsLocal"


def clean(sql):
    """Retire les lignes vides de tête et normalise les fins de ligne (Grafana stocke souvent \\r\\n)."""
    return sql.strip().replace("\r\n", "\n")


def iter_panels(items):
    for panel in items:
        yield panel
        yield from iter_panels(panel.get("panels", []))


def set_mode_default(dashboard):
    """Règle la valeur par défaut de la variable « mode » sur Production. Retourne True si quelque chose change."""
    changed = False
    for var in dashboard.get("templating", {}).get("list", []):
        if var.get("name") != "mode":
            continue
        value = [TARGET_MODE] if var.get("multi") else TARGET_MODE
        current = {"selected": True, "text": value, "value": value}
        if var.get("current") != current:
            var["current"] = current
            changed = True
        for option in var.get("options", []):
            wanted = option.get("value") == TARGET_MODE
            if option.get("selected") != wanted:
                option["selected"] = wanted
                changed = True
    return changed


def fix_cosmetics(dashboard):
    """Unité de date invalide dans les surcharges de champs, et étiquettes avec espace final."""
    changed = False
    for panel in iter_panels(dashboard.get("panels", [])):
        for override in panel.get("fieldConfig", {}).get("overrides", []):
            for prop in override.get("properties", []):
                if prop.get("id") == "unit" and prop.get("value") == INVALID_UNIT:
                    prop["value"] = VALID_UNIT
                    changed = True
    tags = dashboard.get("tags", [])
    stripped = [t.strip() for t in tags]
    if stripped != tags:
        dashboard["tags"] = stripped
        changed = True
    return changed


def process(dashboard):
    """Applique la refonte à un dashboard (objet JSON). Retourne (changements, titres introuvables)."""
    uid = dashboard.get("uid")
    report = {"sql": 0, "time_from": 0, "mode": False, "cosmetic": False}
    wanted = SQL.get(uid, {})
    missing = set(wanted)

    for panel in iter_panels(dashboard.get("panels", [])):
        title = (panel.get("title") or "").strip()
        if title in wanted:
            missing.discard(title)
            for target in panel.get("targets", []):
                new_sql = clean(wanted[title])
                if clean(target.get("rawSql", "")) != new_sql:
                    target["rawSql"] = new_sql
                    report["sql"] += 1
        key = (uid, title)
        if key in TIME_FROM and panel.get("timeFrom") != TIME_FROM[key]:
            panel["timeFrom"] = TIME_FROM[key]
            report["time_from"] += 1

    report["mode"] = set_mode_default(dashboard)
    report["cosmetic"] = fix_cosmetics(dashboard)
    return report, sorted(missing)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Refonte des dashboards Grafana (flux, mode, NULL, fuseau).")
    parser.add_argument("--dir", type=Path, default=DEFAULT_DIR, help="dossier des fichiers JSON")
    parser.add_argument("--check", action="store_true", help="n'écrit rien : indique ce qui serait modifié")
    args = parser.parse_args(argv)

    files = sorted(args.dir.glob("*.json"))
    if not files:
        print(f"ERREUR : aucun fichier JSON dans {args.dir}", file=sys.stderr)
        return 2

    any_change = False
    any_missing = False
    for path in files:
        raw = path.read_bytes()
        try:
            dashboard = json.loads(raw.decode("utf-8-sig"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            print(f"ERREUR : {path.name} illisible : {exc}", file=sys.stderr)
            return 2
        report, missing = process(dashboard)
        changed = report["sql"] or report["time_from"] or report["mode"] or report["cosmetic"]
        any_change |= bool(changed)
        status = "à modifier" if changed else "conforme"
        print(f"{path.name:<32} {status:<11} requêtes={report['sql']} durées={report['time_from']} "
              f"mode={'oui' if report['mode'] else 'non'} cosmétique={'oui' if report['cosmetic'] else 'non'}")
        for title in missing:
            any_missing = True
            print(f"   ATTENTION : panneau attendu introuvable : « {title} » (titre modifié ?)", file=sys.stderr)
        if changed and not args.check:
            eol = "\r\n" if b"\r\n" in raw else "\n"
            text = json.dumps(dashboard, ensure_ascii=False, indent=2).replace("\n", eol)
            path.write_bytes(text.encode("utf-8"))

    if any_missing:
        return 2
    if args.check and any_change:
        return 1
    if any_change:
        print("Dashboards réécrits. Grafana les recharge sous 60 s (ou : docker compose restart grafana).")
    return 0


if __name__ == "__main__":
    sys.exit(main())