"""
statistics.py : statistiques descriptives par couple (mode, flux).

Sert à :
  - documenter le comportement « normal » d'un flux (moyenne, médiane, écart-type) ;
  - fournir des repères pour calibrer les seuils des règles (rules.py) et du z-score (zscore.py).

Lecture seule : aucune écriture en base.

Utilisation :  python -m app.ml.statistics --mode Production --flow ALL
"""
from statistics import fmean, median, stdev

from .db import get_connection


def describe_run(cur, mode, flow):
    """Statistiques par run : durée, fichiers, tentatives, taux d'échec."""
    cur.execute(
        """
        WITH runs AS (
            SELECT e.run_id,
                   e.total_duration_ms,
                   e.files_total,
                   e.files_ok,
                   e.files_failed,
                   COUNT(a.event_id) AS tentatives,
                   COUNT(a.event_id) FILTER (WHERE a.status = 'echec') AS echecs
            FROM transfer_events e
            LEFT JOIN v_file_attempts a
              ON a.run_id = e.run_id AND a.mode = e.mode AND a.flow = e.flow
            WHERE e.event_type = 'run_end' AND e.mode = %s AND e.flow = %s
            GROUP BY e.run_id, e.total_duration_ms, e.files_total, e.files_ok, e.files_failed
        )
        SELECT * FROM runs
        """,
        (mode, flow),
    )
    rows = cur.fetchall()
    if not rows:
        return None

    def stats(values):
        if not values:
            return {"n": 0, "moyenne": None, "mediane": None, "ecart_type": None,
                    "min": None, "max": None}
        return {
            "n": len(values),
            "moyenne": round(fmean(values), 2),
            "mediane": round(median(values), 2),
            "ecart_type": round(stdev(values), 2) if len(values) > 1 else 0.0,
            "min": round(min(values), 2),
            "max": round(max(values), 2),
        }

    durees = [float(r["total_duration_ms"] or 0) for r in rows]
    fichiers = [int(r["files_total"] or 0) for r in rows]
    tentatives = [int(r["tentatives"] or 0) for r in rows]
    taux = [
        100.0 * int(r["echecs"] or 0) / int(r["tentatives"])
        for r in rows if int(r["tentatives"] or 0) > 0
    ]

    return {
        "runs": len(rows),
        "duree_ms": stats(durees),
        "fichiers_total": stats(fichiers),
        "tentatives": stats(tentatives),
        "taux_echec_pct": stats(taux),
    }


def print_stats(mode, flow, s):
    if not s:
        print(f"Mode {mode} | flux {flow} : aucun run.")
        return
    print(f"\n===== Mode {mode} | flux {flow} =====")
    print(f"Runs                : {s['runs']}")
    for name, label in (
        ("duree_ms", "Duree (ms)"),
        ("fichiers_total", "Fichiers / run"),
        ("tentatives", "Tentatives / run"),
        ("taux_echec_pct", "Taux d'echec (%)"),
    ):
        st = s[name]
        if st["n"] == 0:
            print(f"{label:<20}: n/a")
        else:
            print(f"{label:<20}: n={st['n']:<4} "
                  f"moy={st['moyenne']:<10} med={st['mediane']:<10} "
                  f"sd={st['ecart_type']:<10} min={st['min']:<10} max={st['max']}")


def main():
    import argparse
    from .db import MODES, FLOWS
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True, choices=MODES)
    ap.add_argument("--flow", default="RF", choices=list(FLOWS) + ["ALL"])
    args = ap.parse_args()

    conn = get_connection()
    try:
        with conn.cursor() as cur:
            if args.flow == "ALL":
                cur.execute(
                    "SELECT DISTINCT flow FROM transfer_events WHERE mode = %s ORDER BY flow",
                    (args.mode,),
                )
                flows = [r["flow"] for r in cur.fetchall()]
            else:
                flows = [args.flow]
            for f in flows:
                print_stats(args.mode, f, describe_run(cur, args.mode, f))
    finally:
        conn.close()


if __name__ == "__main__":
    main()