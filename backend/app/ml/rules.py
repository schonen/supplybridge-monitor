"""
rules.py : règles métier déterministes (seuils fixes, faciles à expliquer à un responsable).

Chaque règle répond à une question concrète d'exploitation :

  retry_excessif         un fichier atteint SEUIL_RETRY tentatives d'envoi (paliers de gravité)
  degradation_nocturne   taux d'échec élevé sur les tentatives de nuit (heure LOCALE)
  pic_semaine            run d'un jour ouvré avec un taux d'échec élevé
  run_incomplet          run en erreur, interrompu, partiel, ou dont des fichiers n'ont pas été traités
  volume_bas             run terminé « ok » avec bien moins de fichiers que d'habitude
  export_volume_haut     export SSIS dont le nombre de lignes dépasse EXPORT_RATIO x la médiane de son créneau
                         (renvoi massif : date minimale de chargement qui recule, rechargement manuel...)

Multi-flux : chaque analyse porte sur UN couple (mode, flux).
  - Les règles GÉNÉRIQUES s'appliquent à tous les flux.
  - Les règles dont les seuils ont été calibrés à la main sur le flux RF restent limitées à RF, tant qu'elles ne sont
    pas recalibrées sur un autre flux (voir RULE_SCOPE).

Les seuils sont PROVISOIRES : à recalibrer sur l'historique réel (voir backend/sql/calibration_anomalies.sql).
Ces fonctions ne font que LIRE la base : l'écriture est faite par detector.py.

Pour ajouter une règle : écrire une fonction detect_xxx(cur, mode, flow) qui retourne une liste d'Anomaly, l'ajouter
à RULE_SCOPE (périmètre) puis à detect_all (appel).
"""
from .db import Anomaly, TIMEZONE, run_end_event_ids

# --- retry_excessif ---
# Déclenchement à 11 (aligné sur l'alerte Grafana). Avec une probabilité d'échec d'environ 0,52, près de 0,14 % des
# fichiers atteignent 11 tentatives en fonctionnement NORMAL : d'où le palier « low » de 11 à 14.
# Le vrai journal v1 plafonne à 14 ; la v2 abandonne à 15.
SEUIL_RETRY = 11
RETRY_MEDIUM = 15
RETRY_HIGH = 20
RETRY_CRITICAL = 30

# --- degradation_nocturne (heures locales, fenêtre [début, fin[) ---
NUIT_DEBUT_H = 2
NUIT_FIN_H = 6
SEUIL_NUIT_PCT = 70.0
MIN_TENTATIVES_NUIT = 20

# --- pic_semaine ---
SEUIL_SEMAINE_PCT = 65.0
MIN_TENTATIVES_RUN = 50

# --- volume_bas ---
VOLUME_RATIO = 0.5       # alerte si le volume est inférieur à 50 % de la médiane
VOLUME_MIN_RUNS = 20     # médiane fiable à partir de 20 runs non vides

# --- export_volume_haut (flux d'export SSIS : le volume dépend du créneau horaire, voir features.py) ---
EXPORT_RATIO = 8.0       # alerte si lignes >= 8 x médiane du même flux et du même créneau horaire
EXPORT_MIN_LIGNES = 500  # et au moins 500 lignes (évite de signaler 3 lignes contre 0)
EXPORT_MIN_EXPORTS = 30  # médiane fiable à partir de 30 exports du flux

JOURS = {1: "lundi", 2: "mardi", 3: "mercredi", 4: "jeudi",
         5: "vendredi", 6: "samedi", 7: "dimanche"}

# Périmètre des règles : None = tous les flux ; sinon liste des flux sur lesquels les seuils sont calibrés.
RULE_SCOPE = {
    "retry_excessif": None,
    "run_incomplet": None,
    "volume_bas": None,
    "degradation_nocturne": ("RF",),
    "pic_semaine": ("RF",),
    "export_volume_haut": ("FACTURES", "OA_HEADS", "OA_LINES", "FOURNISSEURS", "OPERATEURS"),
}


def rules_for_flow(flow):
    """Noms des règles applicables à un flux (fonction pure : testable sans base de données)."""
    return [name for name, scope in RULE_SCOPE.items() if scope is None or flow in scope]


def retry_severity(n):
    """Gravité selon le nombre de tentatives : 11-14 low, 15-19 medium, 20-29 high, 30 et plus critical."""
    if n >= RETRY_CRITICAL:
        return "critical"
    if n >= RETRY_HIGH:
        return "high"
    if n >= RETRY_MEDIUM:
        return "medium"
    return "low"


def detect_retry_excessif(cur, mode, flow):
    """Un fichier qui atteint SEUIL_RETRY tentatives => 1 anomalie, rattachée à la tentative qui franchit le seuil."""
    cur.execute(
        """
        WITH f AS (
            SELECT run_id, file_name,
                   MAX(attempt) AS max_attempt,
                   BOOL_OR(status = 'succes') AS abouti
            FROM v_file_attempts
            WHERE mode = %(mode)s AND flow = %(flow)s
            GROUP BY run_id, file_name
            HAVING MAX(attempt) >= %(seuil)s
        )
        SELECT a.event_id, a.run_id, a.file_name, f.max_attempt, f.abouti
        FROM f
        JOIN v_file_attempts a
          ON a.run_id = f.run_id AND a.file_name = f.file_name
         AND a.mode = %(mode)s AND a.flow = %(flow)s AND a.attempt = %(seuil)s
        """,
        {"mode": mode, "flow": flow, "seuil": SEUIL_RETRY},
    )
    out = []
    for r in cur.fetchall():
        m = int(r["max_attempt"])
        out.append(Anomaly(
            anomaly_type="regle", rule_name="retry_excessif", severity=retry_severity(m),
            score=float(m),
            description=f"Fichier à {m} tentatives (seuil {SEUIL_RETRY})",
            mode=mode, flow=flow, run_id=str(r["run_id"]), event_id=str(r["event_id"]),
            details={"file_name": r["file_name"], "max_attempt": m,
                     "abouti": bool(r["abouti"]), "seuil": SEUIL_RETRY},
        ))
    return out


def detect_degradation_nocturne(cur, mode, flow, ends):
    """Par run : taux d'échec des tentatives faites entre NUIT_DEBUT_H et NUIT_FIN_H (heure locale)."""
    cur.execute(
        """
        SELECT run_id,
               COUNT(*) AS total,
               COUNT(*) FILTER (WHERE status = 'echec') AS echecs
        FROM v_file_attempts
        WHERE mode = %(mode)s AND flow = %(flow)s
          AND EXTRACT(HOUR FROM event_ts AT TIME ZONE %(tz)s) >= %(h1)s
          AND EXTRACT(HOUR FROM event_ts AT TIME ZONE %(tz)s) <  %(h2)s
        GROUP BY run_id
        HAVING COUNT(*) >= %(min_n)s
        """,
        {"mode": mode, "flow": flow, "tz": TIMEZONE, "h1": NUIT_DEBUT_H, "h2": NUIT_FIN_H,
         "min_n": MIN_TENTATIVES_NUIT},
    )
    out = []
    for r in cur.fetchall():
        total, echecs = int(r["total"]), int(r["echecs"])
        taux = 100.0 * echecs / total
        if taux > SEUIL_NUIT_PCT:
            rid = str(r["run_id"])
            out.append(Anomaly(
                anomaly_type="regle", rule_name="degradation_nocturne", severity="high",
                score=round(taux, 1),
                description=(f"Dégradation nocturne : {taux:.1f}% d'échecs sur {total} "
                             f"tentatives entre {NUIT_DEBUT_H}h et {NUIT_FIN_H}h"),
                mode=mode, flow=flow, run_id=rid, event_id=ends.get(rid),
                details={"echecs": echecs, "total": total, "taux_pct": round(taux, 1),
                         "fenetre_h": [NUIT_DEBUT_H, NUIT_FIN_H], "seuil_pct": SEUIL_NUIT_PCT,
                         "fuseau": TIMEZONE},
            ))
    return out


def detect_pic_semaine(cur, mode, flow, ends):
    """Par run démarré un jour ouvré (lundi-vendredi, heure locale) : taux d'échec supérieur au seuil."""
    cur.execute(
        """
        SELECT run_id,
               COUNT(*) AS total,
               COUNT(*) FILTER (WHERE status = 'echec') AS echecs,
               EXTRACT(ISODOW FROM MIN(event_ts) AT TIME ZONE %(tz)s) AS jour
        FROM v_file_attempts
        WHERE mode = %(mode)s AND flow = %(flow)s
        GROUP BY run_id
        HAVING COUNT(*) >= %(min_n)s
        """,
        {"mode": mode, "flow": flow, "tz": TIMEZONE, "min_n": MIN_TENTATIVES_RUN},
    )
    out = []
    for r in cur.fetchall():
        jour = int(r["jour"])
        total, echecs = int(r["total"]), int(r["echecs"])
        taux = 100.0 * echecs / total
        if 1 <= jour <= 5 and taux > SEUIL_SEMAINE_PCT:
            rid = str(r["run_id"])
            out.append(Anomaly(
                anomaly_type="regle", rule_name="pic_semaine", severity="medium",
                score=round(taux, 1),
                description=f"Pic en semaine : {taux:.1f}% d'échecs un {JOURS[jour]}",
                mode=mode, flow=flow, run_id=rid, event_id=ends.get(rid),
                details={"jour": JOURS[jour], "echecs": echecs, "total": total,
                         "taux_pct": round(taux, 1), "seuil_pct": SEUIL_SEMAINE_PCT},
            ))
    return out


def detect_run_incomplet(cur, mode, flow):
    """Run terminé en erreur / interrompu / partiel, ou dont tous les fichiers n'ont pas été traités."""
    cur.execute(
        """
        SELECT event_id, run_id, status, exit_code, files_ok, files_failed, files_total
        FROM transfer_events
        WHERE event_type = 'run_end' AND mode = %s AND flow = %s
          AND (status IN ('erreur', 'interrompu', 'partiel')
               OR COALESCE(files_ok, 0) + COALESCE(files_failed, 0) < COALESCE(files_total, 0))
        """,
        (mode, flow),
    )
    out = []
    for r in cur.fetchall():
        total = int(r["files_total"] or 0)
        ok = int(r["files_ok"] or 0)
        manquants = max(total - ok, 0)
        sev = "medium" if r["status"] == "partiel" else "high"
        out.append(Anomaly(
            anomaly_type="regle", rule_name="run_incomplet", severity=sev,
            score=float(manquants),
            description=f"Run {r['status']} : {ok}/{total} fichiers traités",
            mode=mode, flow=flow, run_id=str(r["run_id"]), event_id=str(r["event_id"]),
            details={"status": r["status"], "exit_code": r["exit_code"],
                     "files_ok": ok, "files_failed": int(r["files_failed"] or 0),
                     "files_total": total, "manquants": manquants},
        ))
    return out


def detect_volume_bas(cur, mode, flow):
    """Run « ok » dont le volume est < VOLUME_RATIO x médiane des runs non vides (les runs vides sont normaux)."""
    # La requête calcule d'abord la médiane de référence (CTE « ref »), puis compare chaque run à cette médiane.
    cur.execute(
        """
        WITH runs AS (
            SELECT event_id, run_id, status, files_total
            FROM transfer_events
            WHERE event_type = 'run_end' AND mode = %(mode)s AND flow = %(flow)s
              AND COALESCE(files_total, 0) > 0
        ), ref AS (
            SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY files_total) AS med, COUNT(*) AS n
            FROM runs
        )
        SELECT r.event_id, r.run_id, r.files_total, ref.med, ref.n
        FROM runs r CROSS JOIN ref
        WHERE ref.n >= %(min_runs)s AND r.status = 'ok'
          AND r.files_total < %(ratio)s * ref.med
        """,
        {"mode": mode, "flow": flow, "min_runs": VOLUME_MIN_RUNS, "ratio": VOLUME_RATIO},
    )
    out = []
    for r in cur.fetchall():
        n, med = int(r["files_total"]), float(r["med"])
        baisse = 100.0 * (1 - n / med)
        out.append(Anomaly(
            anomaly_type="regle", rule_name="volume_bas",
            severity="high" if n < 0.25 * med else "medium", score=round(baisse, 1),
            description=f"Volume bas : {n} fichiers (médiane {med:.0f}, baisse de {baisse:.0f}%)",
            mode=mode, flow=flow, run_id=str(r["run_id"]), event_id=str(r["event_id"]),
            details={"files_total": n, "mediane": med, "ratio_seuil": VOLUME_RATIO,
                     "runs_de_reference": int(r["n"])},
        ))
    return out


def detect_export_volume_haut(cur, mode, flow):
    """Export dont le volume (lignes, lu dans raw->'rows') dépasse EXPORT_RATIO x la médiane de son créneau horaire."""
    cur.execute(
        """
        WITH e AS (
            SELECT event_id, run_id, file_name, (raw->>%(cle)s)::numeric AS lignes,
                   EXTRACT(HOUR FROM event_ts AT TIME ZONE %(tz)s)::int AS heure
            FROM transfer_events
            WHERE event_type = %(typ)s AND mode = %(mode)s AND flow = %(flow)s AND status = %(ok)s
              AND raw->>%(cle)s IS NOT NULL
        ), ref AS (
            SELECT heure, PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY lignes) AS med, COUNT(*) AS n
            FROM e GROUP BY heure
        ), tot AS (
            SELECT COUNT(*) AS n, PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY lignes) AS med FROM e
        ), j AS (
            -- creneau habituel (>= 5 exports) sinon mediane de tout le flux : les relances manuelles hors horaires
            -- (07h51, 14h39...) n'ont pas de creneau, c'est pourtant la que se cachent les renvois massifs
            SELECT e.event_id, e.run_id, e.file_name, e.lignes, e.heure,
                   GREATEST(CASE WHEN ref.n >= 5 THEN ref.med ELSE tot.med END, 1) AS med
            FROM e LEFT JOIN ref USING (heure) CROSS JOIN tot
            WHERE tot.n >= %(min_exports)s
        )
        SELECT event_id, run_id, file_name, lignes, heure, med
        FROM j
        WHERE lignes >= %(min_lignes)s AND lignes >= %(ratio)s * med
        """,
        {"mode": mode, "flow": flow, "tz": TIMEZONE, "cle": "rows", "typ": "file_attempt", "ok": "succes",
         "min_exports": EXPORT_MIN_EXPORTS, "min_lignes": EXPORT_MIN_LIGNES, "ratio": EXPORT_RATIO},
    )
    out = []
    for r in cur.fetchall():
        lignes, med = int(r["lignes"]), float(r["med"])
        fois = lignes / med
        sev = "critical" if fois >= 50 else "high" if fois >= 20 else "medium"
        out.append(Anomaly(
            anomaly_type="regle", rule_name="export_volume_haut", severity=sev, score=round(fois, 1),
            description=f"Export de {lignes} lignes : {fois:.0f} fois la médiane du créneau {int(r['heure'])}h ({med:.0f})",
            mode=mode, flow=flow, run_id=str(r["run_id"]), event_id=str(r["event_id"]),
            details={"lignes": lignes, "mediane_creneau": med, "facteur": round(fois, 1),
                     "heure_locale": int(r["heure"]), "fichier": r["file_name"],
                     "seuil_facteur": EXPORT_RATIO},
        ))
    return out


def detect_all(cur, mode, flow):
    """Lance toutes les règles applicables au flux et retourne les anomalies trouvées."""
    ends = run_end_event_ids(cur, mode, flow)    # run_id -> événement de fin, pour dater les anomalies de run
    active = set(rules_for_flow(flow))
    out = []
    if "retry_excessif" in active:
        out += detect_retry_excessif(cur, mode, flow)
    if "degradation_nocturne" in active:
        out += detect_degradation_nocturne(cur, mode, flow, ends)
    if "pic_semaine" in active:
        out += detect_pic_semaine(cur, mode, flow, ends)
    if "run_incomplet" in active:
        out += detect_run_incomplet(cur, mode, flow)
    if "volume_bas" in active:
        out += detect_volume_bas(cur, mode, flow)
    if "export_volume_haut" in active:
        out += detect_export_volume_haut(cur, mode, flow)
    return out
