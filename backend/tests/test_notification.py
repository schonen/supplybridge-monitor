"""Tests des alertes e-mail : sélection par gravité, contenu échappé, tolérance aux pannes SMTP (sans réseau réel)."""
import smtplib

import pytest

from app.core import config
from app.services import notification_service as ns
from app.services.notification_service import AlertItem


def settings_with(monkeypatch, **env):
    for name, value in env.items():
        monkeypatch.setenv(name, value)
    config.get_settings.cache_clear()
    return config.get_settings()


MAIL_ENV = dict(SMTP_HOST="smtp.test.local", SMTP_PORT="25", SMTP_SECURITY="none",
                SMTP_FROM="supervision@test.local", ALERT_EMAIL_TO="a@test.local, b@test.local")


def item(severity="critical", flow="RF", description="Fichier à 30 tentatives"):
    return AlertItem(mode="Production", flow=flow, severity=severity, rule_name="retry_excessif",
                     description=description)


class TestSelection:
    def test_ne_garde_que_la_gravite_demandee_les_plus_graves_d_abord(self):
        items = [item("low"), item("high"), item("critical"), item("medium")]
        assert [i.severity for i in ns.select_alerts(items, "high")] == ["critical", "high"]

    def test_gravite_minimale_inconnue_retombe_sur_critical(self):
        assert [i.severity for i in ns.select_alerts([item("high"), item("critical")], "n'importe quoi")] == ["critical"]


class TestContenu:
    def test_le_contenu_de_la_base_est_echappe_dans_le_html(self, monkeypatch):
        s = settings_with(monkeypatch, **MAIL_ENV)
        msg = ns.build_message([item(description="<script>alert(1)</script>")], s)
        html_part = msg.get_body(preferencelist=("html",)).get_content()
        assert "<script>" not in html_part and "&lt;script&gt;" in html_part
        assert msg["To"] == "a@test.local, b@test.local"

    def test_message_tronque_au_dela_de_la_limite(self, monkeypatch):
        s = settings_with(monkeypatch, **MAIL_ENV)
        msg = ns.build_message([item(flow=f"F{i}") for i in range(45)], s)
        assert "et 15 autre(s)" in msg.get_body(preferencelist=("plain",)).get_content()


class FakeSMTP:
    """Faux serveur : mémorise ce qu'on lui envoie, ne touche pas au réseau."""
    sent = []
    fail = False

    def __init__(self, host, port, timeout=None, context=None):
        if FakeSMTP.fail:
            raise ConnectionRefusedError("serveur injoignable")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def starttls(self, context=None):
        pass

    def login(self, user, password):
        pass

    def send_message(self, msg):
        FakeSMTP.sent.append(msg)


@pytest.fixture
def fake_smtp(monkeypatch):
    FakeSMTP.sent, FakeSMTP.fail = [], False
    monkeypatch.setattr(smtplib, "SMTP", FakeSMTP)
    monkeypatch.setattr(smtplib, "SMTP_SSL", FakeSMTP)
    return FakeSMTP


class TestEnvoi:
    def test_un_seul_message_recapitulatif(self, monkeypatch, fake_smtp):
        s = settings_with(monkeypatch, **MAIL_ENV)
        assert ns.notify_new_anomalies([item(), item(flow="FACTURES"), item("low")], s) is True
        assert len(fake_smtp.sent) == 1
        assert "2 nouvelle(s) anomalie(s) critical" in fake_smtp.sent[0]["Subject"]

    def test_rien_a_signaler_aucun_envoi(self, monkeypatch, fake_smtp):
        s = settings_with(monkeypatch, **MAIL_ENV)
        assert ns.notify_new_anomalies([item("low"), item("medium")], s) is False
        assert fake_smtp.sent == []

    def test_messagerie_non_configuree_ne_leve_pas_d_erreur(self, monkeypatch, fake_smtp):
        s = settings_with(monkeypatch)
        assert ns.notify_new_anomalies([item()], s) is False
        assert fake_smtp.sent == []

    def test_panne_smtp_ne_fait_pas_echouer_la_detection(self, monkeypatch, fake_smtp):
        s = settings_with(monkeypatch, **MAIL_ENV)
        fake_smtp.fail = True
        assert ns.notify_new_anomalies([item()], s) is False      # journalisé, jamais propagé
