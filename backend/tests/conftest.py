"""
conftest.py : outils communs aux tests de l'API.

Les tests sans base de données isolent la configuration : chaque scénario pose ses propres variables d'environnement
puis les retire. Aucun test ne lit un vrai fichier .env ni ne contacte un vrai serveur.
"""
import os

import pytest
from fastapi.testclient import TestClient

from app.core import config, security

# Variables susceptibles d'influencer les tests : on les retire avant chaque scénario.
_CONFIG_VARS = (
    "API_READ_KEY", "API_ADMIN_KEY", "API_AUTH_DISABLED", "API_TOKEN_SECRET", "API_BEHIND_PROXY",
    "PORTAL_LOGIN_ID", "PORTAL_LOGIN_SECRET", "PORTAL_READONLY_ID", "PORTAL_READONLY_SECRET",
    "SMTP_HOST", "SMTP_PORT", "SMTP_SECURITY", "SMTP_USER", "SMTP_PASSWORD", "SMTP_FROM",
    "ALERT_EMAIL_TO", "ALERT_MIN_SEVERITY", "DETECTION_MODES",
)


@pytest.fixture(autouse=True)
def clean_environment(monkeypatch):
    """Environnement vierge avant et après chaque test ; réinitialise aussi la limitation de connexions."""
    for name in _CONFIG_VARS:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.chdir(os.path.dirname(__file__))        # évite de lire un éventuel backend/.env
    config.get_settings.cache_clear()
    security.login_throttle._failures.clear()
    yield
    config.get_settings.cache_clear()


@pytest.fixture
def make_client(monkeypatch):
    """Fabrique un client de test avec les variables d'environnement demandées : make_client(API_READ_KEY="x")."""
    def _make(**env):
        for name, value in env.items():
            monkeypatch.setenv(name, value)
        config.get_settings.cache_clear()
        from app.main import create_app
        return TestClient(create_app(), raise_server_exceptions=False)
    return _make
