"""
notification_service.py : alertes par e-mail lorsque le détecteur trouve de NOUVELLES anomalies graves.

Fonctionnement :
  1. detector.py enregistre les anomalies en base ; seules celles réellement INSÉRÉES (donc jamais signalées
     auparavant) sont transmises ici : une même anomalie ne génère jamais deux e-mails.
  2. On retient celles dont la gravité atteint ALERT_MIN_SEVERITY (défaut : critical).
  3. Un seul message récapitulatif est envoyé à tous les destinataires (ALERT_EMAIL_TO).

Garanties :
  - Une panne de messagerie ne fait JAMAIS échouer la détection : l'erreur est journalisée, la fonction retourne False.
  - Le contenu venant de la base est échappé avant d'être inséré dans le HTML (pas d'injection dans le message).
  - Le serveur SMTP, le chiffrement et les identifiants sont configurables (voir core/config.py) : relais interne de
    l'entreprise (sans authentification), Office 365, Gmail avec mot de passe d'application, etc.
"""
import html
import logging
import smtplib
import ssl
from dataclasses import dataclass
from email.message import EmailMessage

from ..core.config import get_settings
from ..core.domain import SEVERITY_RANK

log = logging.getLogger("supervision.notification")

_SMTP_TIMEOUT_SECONDS = 20
_MAX_ROWS_IN_MAIL = 30          # au-delà, le message indique « et N autres » pour rester lisible


@dataclass(frozen=True)
class AlertItem:
    """Résumé d'une anomalie à signaler dans l'e-mail."""
    mode: str
    flow: str
    severity: str
    rule_name: str
    description: str


def select_alerts(items, min_severity):
    """Ne garde que les anomalies dont la gravité est >= min_severity, les plus graves d'abord."""
    floor = SEVERITY_RANK.get(min_severity, SEVERITY_RANK["critical"])
    kept = [i for i in items if SEVERITY_RANK.get(i.severity, 0) >= floor]
    return sorted(kept, key=lambda i: (-SEVERITY_RANK.get(i.severity, 0), i.flow, i.rule_name))


def build_message(items, settings):
    """Construit le message (texte + HTML) récapitulant les anomalies. Fonction pure : testable sans réseau."""
    worst = items[0].severity
    modes = sorted({i.mode for i in items})
    subject = f"[Supervision M3] {len(items)} nouvelle(s) anomalie(s) {worst} - {', '.join(modes)}"

    shown = items[:_MAX_ROWS_IN_MAIL]
    hidden = len(items) - len(shown)

    text_lines = [f"Le détecteur a trouvé {len(items)} nouvelle(s) anomalie(s) de gravité {settings.alert_min_severity} "
                  f"ou plus.", ""]
    text_lines += [f"- [{i.severity}] {i.mode}/{i.flow} - {i.rule_name} : {i.description}" for i in shown]
    if hidden:
        text_lines.append(f"... et {hidden} autre(s).")
    text_lines += ["", "Consultez l'interface de supervision pour analyser et clôturer ces anomalies.",
                   "Message automatique, ne pas répondre."]

    esc = html.escape
    rows = "".join(
        f"<tr><td style='padding:6px 10px;border-bottom:1px solid #e5e7eb'><b>{esc(i.severity)}</b></td>"
        f"<td style='padding:6px 10px;border-bottom:1px solid #e5e7eb'>{esc(i.mode)}/{esc(i.flow)}</td>"
        f"<td style='padding:6px 10px;border-bottom:1px solid #e5e7eb'>{esc(i.rule_name)}</td>"
        f"<td style='padding:6px 10px;border-bottom:1px solid #e5e7eb'>{esc(i.description)}</td></tr>"
        for i in shown)
    more = f"<p>... et {hidden} autre(s).</p>" if hidden else ""
    html_body = (
        "<html><body style='font-family:Arial,sans-serif;color:#1f2937'>"
        "<div style='border-left:5px solid #dc2626;background:#f9fafb;padding:16px 20px'>"
        f"<h2 style='margin:0 0 8px;color:#dc2626'>Alerte de supervision</h2>"
        f"<p>{len(items)} nouvelle(s) anomalie(s) de gravité <b>{esc(settings.alert_min_severity)}</b> ou plus.</p></div>"
        "<table style='border-collapse:collapse;margin-top:16px;font-size:14px'>"
        "<tr style='background:#f3f4f6;text-align:left'><th style='padding:6px 10px'>Gravité</th>"
        "<th style='padding:6px 10px'>Flux</th><th style='padding:6px 10px'>Règle</th>"
        "<th style='padding:6px 10px'>Description</th></tr>"
        f"{rows}</table>{more}"
        "<p style='font-size:12px;color:#6b7280;margin-top:24px'>Message automatique de la plateforme de "
        "supervision M3 / Portail Fournisseur. Ne pas répondre.</p></body></html>")

    msg = EmailMessage()
    msg["Subject"] = subject
    msg["From"] = f"Supervision M3 <{settings.mail_sender}>"
    msg["To"] = ", ".join(settings.alert_recipients)
    msg.set_content("\n".join(text_lines))
    msg.add_alternative(html_body, subtype="html")
    return msg


def _send(msg, settings):
    """Ouvre la connexion SMTP selon SMTP_SECURITY, s'authentifie si un identifiant est fourni, envoie."""
    security = settings.smtp_security.lower()
    context = ssl.create_default_context()      # vérifie le certificat du serveur (jamais désactivé)
    if security == "ssl":
        server = smtplib.SMTP_SSL(settings.smtp_host, settings.smtp_port, timeout=_SMTP_TIMEOUT_SECONDS,
                                  context=context)
    else:
        server = smtplib.SMTP(settings.smtp_host, settings.smtp_port, timeout=_SMTP_TIMEOUT_SECONDS)
    with server:
        if security == "starttls":
            server.starttls(context=context)
        if settings.smtp_user:
            server.login(settings.smtp_user, settings.smtp_password)
        server.send_message(msg)


def notify_new_anomalies(items, settings=None):
    """
    Point d'entrée appelé par le détecteur. `items` : AlertItem des anomalies nouvellement enregistrées.
    Retourne True si un e-mail a été envoyé, False sinon (rien à signaler, messagerie non configurée ou en panne).
    """
    settings = settings or get_settings()
    selected = select_alerts(items, settings.alert_min_severity)
    if not selected:
        return False
    if not settings.mail_enabled:
        log.warning("%d anomalie(s) à signaler mais la messagerie n'est pas configurée "
                    "(SMTP_HOST, ALERT_EMAIL_TO, SMTP_FROM/SMTP_USER) : aucun e-mail envoyé.", len(selected))
        return False
    try:
        _send(build_message(selected, settings), settings)
    except (smtplib.SMTPException, OSError) as exc:
        log.error("envoi de l'e-mail d'alerte impossible (%s:%s) : %s", settings.smtp_host, settings.smtp_port, exc)
        return False
    log.info("e-mail d'alerte envoyé à %d destinataire(s) : %d anomalie(s)", len(settings.alert_recipients),
             len(selected))
    return True


def send_test_message(settings=None):
    """Envoie un message de test (commande `python -m app.services.notification_service`). Lève l'erreur réelle."""
    settings = settings or get_settings()
    if not settings.mail_enabled:
        raise RuntimeError("Messagerie non configurée : définir SMTP_HOST, SMTP_FROM (ou SMTP_USER) et ALERT_EMAIL_TO.")
    msg = EmailMessage()
    msg["Subject"] = "[Supervision M3] Message de test"
    msg["From"] = f"Supervision M3 <{settings.mail_sender}>"
    msg["To"] = ", ".join(settings.alert_recipients)
    msg.set_content("Ce message confirme que l'envoi d'alertes par e-mail fonctionne.")
    _send(msg, settings)


if __name__ == "__main__":
    from ..core.logging import configure_logging
    configure_logging(plain=True)
    send_test_message()
    print("Message de test envoyé.")
