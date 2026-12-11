"""
Tests d'intégration de l'API AVEC une vraie base PostgreSQL. Ignorés par défaut.

Pré-requis : une base de TEST dont les migrations sont appliquées. Les tests insèrent puis suppriment leurs propres
lignes (mode « Test », hôte « pytest », run_id uniques) : DB_USER / DB_PASSWORD doivent donc désigner le compte
PROPRIÉTAIRE de cette base (le compte supervision_api n'a volontairement pas le droit d'écrire des événements).
Ne jamais les lancer sur la base de production.

Lancement (depuis le dossier backend) :
    API_TEST_DB=1 DB_HOST=localhost DB_NAME=supervision_test DB_USER=supervision DB_PASSWORD=... python -m pytest tests/test_api_db.py -v
"""
import json
import os
import unittest
import uuid
from datetime import datetime, timedelta, timezone

from fastapi.testclient import TestClient

from app.core import config

RUN = os.getenv("API_TEST_DB") == "1"
H_READ = {"X-API-Key": "lecture-test"}
H_ADMIN = {"X-API-Key": "admin-test"}


@unittest.skipUnless(RUN, "API_TEST_DB=1 requis (base PostgreSQL)")
class TestApiAvecBase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ.update(API_READ_KEY="lecture-test", API_ADMIN_KEY="admin-test")
        os.environ.pop("API_AUTH_DISABLED", None)
        config.get_settings.cache_clear()
        from app.db import session
        session.close_pool()
        from app.main import create_app
        cls.client = TestClient(create_app())
        cls.client.__enter__()
        from app.ml.db import get_connection
        cls.conn = get_connection()
        cls.conn.autocommit = True
        cls.cur = cls.conn.cursor()
        # Nettoyage préalable (reste d'un run précédent interrompu) puis nettoyage garanti, même si setUp échoue
        cls.cur.execute("DELETE FROM transfer_events WHERE host = 'pytest'")
        cls.addClassCleanup(cls._cleanup)
        cls.run_id = str(uuid.uuid4())
        t0 = datetime.now(timezone.utc) - timedelta(hours=2)
        cls.ids = {}
        for typ, dt in (("run_start", t0), ("file_attempt", t0 + timedelta(seconds=5)),
                        ("run_end", t0 + timedelta(seconds=9))):
            eid = str(uuid.uuid4())
            cls.ids[typ] = eid
            cls.cur.execute(
                """INSERT INTO transfer_events (event_id, event_ts, event_type, run_id, flow, mode, host, status,
                       file_name, attempt, files_ok, files_failed, files_total, total_duration_ms, raw)
                   VALUES (%s,%s,%s,%s,'RF','Test','pytest',%s,%s,%s,%s,%s,%s,%s,%s)""",
                (eid, dt, typ, cls.run_id, {"run_start": None, "file_attempt": "succes", "run_end": "ok"}[typ],
                 "fichier_test.pdf" if typ == "file_attempt" else None, 1 if typ == "file_attempt" else None,
                 1 if typ == "run_end" else None, 0 if typ == "run_end" else None, 1 if typ != "file_attempt" else None,
                 9000 if typ == "run_end" else None, json.dumps({"rows": 42})))
        cls.cur.execute(
            """INSERT INTO anomalies (event_id, run_id, mode, flow, anomaly_type, rule_name, score, severity, description)
               VALUES (%s,%s,'Test','RF','regle','test_api',12.5,'high','anomalie de test') RETURNING id""",
            (cls.ids["run_end"], cls.run_id))
        cls.anomaly_id = cls.cur.fetchone()["id"]

    @classmethod
    def _cleanup(cls):
        cls.cur.execute("DELETE FROM anomalies WHERE run_id = %s", (cls.run_id,))
        cls.cur.execute("DELETE FROM transfer_events WHERE run_id = %s", (cls.run_id,))
        cls.conn.close()
        cls.client.__exit__(None, None, None)

    def test_health_db(self):
        r = self.client.get("/health/db")
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json()["status"], "ok", r.json())

    def test_liste_filtree_et_pagination(self):
        r = self.client.get("/api/v1/anomalies", params={"run_id": self.run_id}, headers=H_READ)
        self.assertEqual(r.status_code, 200, r.text)
        body = r.json()
        self.assertEqual(body["total"], 1)
        self.assertEqual(body["items"][0]["anomaly_id"], self.anomaly_id)
        self.assertEqual(body["items"][0]["severity_rank"], 3)
        self.assertEqual(body["items"][0]["score"], 12.5)

    def test_filtre_gravite_minimale(self):
        r = self.client.get("/api/v1/anomalies", params={"run_id": self.run_id, "severity_min": "critical"}, headers=H_READ)
        self.assertEqual(r.json()["total"], 0)

    def test_detail_et_404(self):
        self.assertEqual(self.client.get(f"/api/v1/anomalies/{self.anomaly_id}", headers=H_READ).status_code, 200)
        self.assertEqual(self.client.get("/api/v1/anomalies/999999999", headers=H_READ).status_code, 404)

    def test_runs_et_evenements(self):
        r = self.client.get("/api/v1/runs", params={"mode": "Test", "flow": "RF"}, headers=H_READ)
        self.assertEqual(r.status_code, 200)
        runs = [x for x in r.json()["items"] if x["run_id"] == self.run_id]
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0]["status"], "ok")
        r = self.client.get("/api/v1/events", params={"run_id": self.run_id, "event_type": "file_attempt"}, headers=H_READ)
        self.assertEqual(r.json()["total"], 1)
        self.assertEqual(r.json()["items"][0]["rows"], 42)

    def test_flux_sante(self):
        r = self.client.get("/api/v1/flows", params={"mode": "Test", "flow": "RF"}, headers=H_READ)
        self.assertEqual(r.status_code, 200)
        self.assertTrue(r.json())

    def test_resume(self):
        r = self.client.get("/api/v1/anomalies/summary", params={"mode": "Test", "flow": "RF"}, headers=H_READ)
        self.assertEqual(r.status_code, 200)
        self.assertTrue(any(x["severity"] == "high" and x["n"] >= 1 for x in r.json()))

    def test_cloture_puis_reouverture(self):
        url = f"/api/v1/anomalies/{self.anomaly_id}"
        r = self.client.post(url + "/resolve", json={"resolved_by": "Frank", "note": "test"}, headers=H_ADMIN)
        self.assertEqual(r.status_code, 200, r.text)
        self.assertTrue(r.json()["resolved"])
        self.assertEqual(r.json()["resolved_by"], "Frank")
        self.assertEqual(self.client.post(url + "/resolve", json={"resolved_by": "Frank"}, headers=H_ADMIN).status_code, 409)
        r = self.client.post(url + "/reopen", headers=H_ADMIN)
        self.assertEqual(r.status_code, 200)
        self.assertFalse(r.json()["resolved"])
        self.assertEqual(self.client.post(url + "/reopen", headers=H_ADMIN).status_code, 409)

    def test_cloture_inconnue_404(self):
        r = self.client.post("/api/v1/anomalies/999999999/resolve", json={"resolved_by": "Frank"}, headers=H_ADMIN)
        self.assertEqual(r.status_code, 404)

    def test_tri_injecte_refuse_422(self):
        r = self.client.get("/api/v1/anomalies", params={"sort": "score; DROP TABLE anomalies"}, headers=H_READ)
        self.assertEqual(r.status_code, 422)

    def test_limite_de_pagination_bornee(self):
        self.assertEqual(self.client.get("/api/v1/anomalies", params={"limit": 100000}, headers=H_READ).status_code, 422)

    def test_detection_refuse_flux_inconnu(self):
        r = self.client.post("/api/v1/detection/run", json={"mode": "Test", "flow": "XYZ"}, headers=H_ADMIN)
        self.assertEqual(r.status_code, 422)


if __name__ == "__main__":
    unittest.main()
