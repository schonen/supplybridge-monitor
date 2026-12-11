"""Tests de l'API SANS base de données : accès, schémas, filtres SQL paramétrés, documentation OpenAPI."""
from datetime import datetime, timezone
from decimal import Decimal
from uuid import uuid4

import pytest
from pydantic import ValidationError

from app.core.domain import SEVERITY_RANK
from app.models.anomaly import SORT_COLUMNS, SortField
from app.schemas.anomaly import AnomalyOut, ResolveIn
from app.services.anomaly_service import _filters


class TestAccesParCleApi:
    def test_sans_configuration_les_routes_protegees_sont_fermees(self, make_client):
        assert make_client().get("/api/v1/anomalies").status_code == 503

    def test_sans_cle_ou_mauvaise_cle_401(self, make_client):
        c = make_client(API_READ_KEY="lecture-123", API_ADMIN_KEY="admin-456")
        assert c.get("/api/v1/anomalies").status_code == 401
        assert c.get("/api/v1/anomalies", headers={"X-API-Key": "nope"}).status_code == 401

    def test_cle_lecture_ne_peut_pas_administrer(self, make_client):
        c = make_client(API_READ_KEY="lecture-123", API_ADMIN_KEY="admin-456")
        headers = {"X-API-Key": "lecture-123"}
        assert c.post("/api/v1/anomalies/1/resolve", json={"resolved_by": "frank"}, headers=headers).status_code == 403
        assert c.post("/api/v1/detection/run", json={"mode": "Test"}, headers=headers).status_code == 403

    def test_health_est_public(self, make_client):
        r = make_client(API_READ_KEY="lecture-123").get("/health")
        assert r.status_code == 200 and r.json()["status"] == "ok"

    def test_cle_vide_ne_donne_jamais_acces(self, make_client):
        c = make_client(API_READ_KEY="lecture-123")
        assert c.get("/api/v1/anomalies", headers={"X-API-Key": ""}).status_code == 401


class TestVerrouDetection:
    def test_une_seule_detection_a_la_fois(self):
        from app.services import detection_service as d
        assert d.try_acquire()
        try:
            assert not d.try_acquire()            # la 2e demande est refusée tant que la 1re tourne
        finally:
            d._lock.release()
        assert d.try_acquire()                    # libéré : une nouvelle détection est possible
        d._lock.release()


class TestSchemasEtFiltres:
    def test_score_decimal_devient_float(self):
        a = AnomalyOut(anomaly_id=1, mode="Test", flow="RF", anomaly_type="regle", rule_name="x", severity="high",
                       severity_rank=3, score=Decimal("86.1000"), detected_at=datetime.now(timezone.utc),
                       event_ts=datetime.now(timezone.utc), run_id=uuid4(), resolved=False)
        assert a.score == 86.1

    def test_resolution_exige_un_nom(self):
        with pytest.raises(ValidationError):
            ResolveIn(resolved_by="")
        assert ResolveIn(resolved_by="Frank", note="faux positif").note == "faux positif"

    def test_filtres_parametres_sans_valeur_dans_le_sql(self):
        conditions, params = _filters(mode="Historique", flow="FACTURES", severity_min="high", resolved=False)
        sql = " AND ".join(conditions)
        assert "Historique" not in sql                         # la valeur est dans les paramètres, pas dans le SQL
        assert params["mode"] == "Historique"
        assert params["rank"] == SEVERITY_RANK["high"]
        assert "resolved = %(resolved)s" in sql
        assert _filters(run_id="aaaa")[1] == {"run_id": "aaaa"}

    def test_gravite_exacte_prioritaire_sur_gravite_minimale(self):
        conditions, params = _filters(severity="medium", severity_min="high")
        assert params == {"severity": "medium"}
        assert conditions == ["severity = %(severity)s"]

    def test_tri_par_liste_blanche(self):
        assert set(SORT_COLUMNS) == {"event_ts", "detected_at", "score", "severity"}

    def test_injection_dans_le_tri_impossible(self, make_client):
        with pytest.raises(ValueError):
            SortField("score; DROP TABLE anomalies")          # une valeur hors liste ne passe jamais la validation
        spec = make_client(API_AUTH_DISABLED="1").get("/openapi.json").json()
        assert set(spec["components"]["schemas"]["SortField"]["enum"]) == {"event_ts", "detected_at", "score", "severity"}

    def test_openapi_decrit_les_routes(self, make_client):
        paths = make_client(API_AUTH_DISABLED="1").get("/openapi.json").json()["paths"]
        for p in ("/health", "/api/v1/auth/login", "/api/v1/auth/me", "/api/v1/anomalies",
                  "/api/v1/anomalies/{anomaly_id}/resolve", "/api/v1/flows", "/api/v1/runs", "/api/v1/events",
                  "/api/v1/detection/run"):
            assert p in paths

    def test_severity_exposee_dans_l_api(self, make_client):
        spec = make_client(API_AUTH_DISABLED="1").get("/openapi.json").json()
        names = {p["name"] for p in spec["paths"]["/api/v1/anomalies"]["get"]["parameters"]}
        assert {"severity", "severity_min"} <= names


class TestConfiguration:
    def test_secrets_d_exemple_detectes(self):
        from app.core.config import Settings
        s = Settings(db_password="CHANGER_MOT_DE_PASSE_API", token_secret="vrai-secret", portal_login_secret="")
        assert s.placeholder_secrets == ("DB_PASSWORD",)

    def test_listes_separees_par_des_virgules(self):
        from app.core.config import Settings
        s = Settings(alert_email_to_raw=" a@x.y ,, b@x.y", detection_modes_raw="Production, Bidon, Test")
        assert s.alert_recipients == ("a@x.y", "b@x.y")
        assert s.detection_modes == ("Production", "Test")      # le mode inconnu est ignoré
