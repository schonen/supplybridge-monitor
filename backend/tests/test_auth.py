"""Tests de la connexion à l'interface web : jetons signés, rôles, expiration, limitation des tentatives."""
import time

import jwt

from app.core import config
from app.core.security import (ROLE_ADMIN, ROLE_READ, Identity, authenticate_portal_user, decode_token, issue_token)

ENV = dict(PORTAL_LOGIN_ID="admin", PORTAL_LOGIN_SECRET="mot-de-passe-admin",
           PORTAL_READONLY_ID="lecteur", PORTAL_READONLY_SECRET="mot-de-passe-lecteur",
           API_TOKEN_SECRET="secret-de-test-assez-long-pour-hs256-0123456789")


def login(client, login_id, password):
    return client.post("/api/v1/auth/login", json={"login_id": login_id, "password": password})


class TestConnexion:
    def test_connexion_non_configuree_503(self, make_client):
        assert login(make_client(), "admin", "x").status_code == 503

    def test_mauvais_mot_de_passe_401(self, make_client):
        assert login(make_client(**ENV), "admin", "faux").status_code == 401

    def test_connexion_admin_retourne_un_jeton_utilisable(self, make_client):
        c = make_client(**ENV)
        r = login(c, "admin", ENV["PORTAL_LOGIN_SECRET"])
        assert r.status_code == 200
        body = r.json()
        assert body["role"] == ROLE_ADMIN and body["token_type"] == "bearer"
        me = c.get("/api/v1/auth/me", headers={"Authorization": f"Bearer {body['access_token']}"})
        assert me.status_code == 200 and me.json() == {"user": "admin", "role": "admin"}

    def test_compte_lecture_seule_ne_peut_pas_administrer(self, make_client):
        c = make_client(**ENV)
        token = login(c, "lecteur", ENV["PORTAL_READONLY_SECRET"]).json()["access_token"]
        headers = {"Authorization": f"Bearer {token}"}
        assert c.get("/api/v1/auth/me", headers=headers).json()["role"] == ROLE_READ
        r = c.post("/api/v1/anomalies/1/resolve", json={"resolved_by": "lecteur"}, headers=headers)
        assert r.status_code == 403

    def test_sans_jeton_401(self, make_client):
        assert make_client(**ENV).get("/api/v1/auth/me").status_code == 401

    def test_jeton_falsifie_refuse(self, make_client):
        c = make_client(**ENV)
        forged = jwt.encode({"sub": "pirate", "role": "admin", "exp": time.time() + 600}, "autre-secret-de-32-octets-minimum-0123456",
                            algorithm="HS256")
        assert c.get("/api/v1/auth/me", headers={"Authorization": f"Bearer {forged}"}).status_code == 401

    def test_la_cle_api_reste_acceptee_en_parallele(self, make_client):
        c = make_client(API_ADMIN_KEY="cle-machine", **ENV)
        assert c.get("/api/v1/auth/me", headers={"X-API-Key": "cle-machine"}).json()["role"] == ROLE_ADMIN


class TestJetons:
    def test_jeton_expire_refuse(self, monkeypatch):
        monkeypatch.setenv("API_TOKEN_SECRET", ENV["API_TOKEN_SECRET"])
        config.get_settings.cache_clear()
        settings = config.get_settings()
        expired = jwt.encode({"sub": "admin", "role": "admin", "exp": time.time() - 10},
                             settings.token_secret, algorithm="HS256")
        assert decode_token(expired, settings) is None

    def test_role_inconnu_refuse(self, monkeypatch):
        monkeypatch.setenv("API_TOKEN_SECRET", ENV["API_TOKEN_SECRET"])
        config.get_settings.cache_clear()
        settings = config.get_settings()
        token = jwt.encode({"sub": "x", "role": "superuser", "exp": time.time() + 60},
                           settings.token_secret, algorithm="HS256")
        assert decode_token(token, settings) is None

    def test_aller_retour(self, monkeypatch):
        monkeypatch.setenv("API_TOKEN_SECRET", ENV["API_TOKEN_SECRET"])
        config.get_settings.cache_clear()
        settings = config.get_settings()
        token, _ = issue_token(Identity("alice", ROLE_READ), settings)
        assert decode_token(token, settings) == Identity("alice", ROLE_READ)

    def test_identifiants_vides_jamais_valides(self, monkeypatch):
        config.get_settings.cache_clear()
        assert authenticate_portal_user("", "", config.get_settings()) is None


class TestAntiForceBrute:
    def test_blocage_apres_cinq_echecs(self, make_client):
        c = make_client(**ENV)
        codes = [login(c, "admin", "faux").status_code for _ in range(5)]
        assert codes == [401] * 5
        # Même avec le BON mot de passe, la 6e tentative est refusée tant que la fenêtre n'est pas écoulée.
        assert login(c, "admin", ENV["PORTAL_LOGIN_SECRET"]).status_code == 429

    def test_un_succes_remet_le_compteur_a_zero(self, make_client):
        c = make_client(**ENV)
        for _ in range(4):
            login(c, "admin", "faux")
        assert login(c, "admin", ENV["PORTAL_LOGIN_SECRET"]).status_code == 200
        assert [login(c, "admin", "faux").status_code for _ in range(4)] == [401] * 4
