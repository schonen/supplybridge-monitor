"""
config.py : paramètres de l'application, lus dans les variables d'environnement.

Règle d'or : AUCUN secret dans le code ni dans le dépôt. Tout ce qui est sensible (mots de passe, clés) vient de
l'environnement (fichier .env hors Git, secrets Docker, variables du service Windows...).

Catalogue des variables (toutes optionnelles sauf mention) :

  Base de données
    DB_HOST, DB_PORT, DB_NAME, DB_USER   adresse et compte PostgreSQL (compte dédié « supervision_api », moindre privilège)
    DB_PASSWORD                          mot de passe : aucune valeur par défaut

  Accès à l'API
    API_READ_KEY, API_ADMIN_KEY          clés des clients machine (en-tête X-API-Key) : lecture / administration
    PORTAL_LOGIN_ID, PORTAL_LOGIN_SECRET           compte administrateur de l'interface web
    PORTAL_READONLY_ID, PORTAL_READONLY_SECRET     compte « lecture seule » de l'interface web (facultatif)
    API_TOKEN_SECRET                     secret de signature des sessions web (si vide : aléatoire, sessions perdues au redémarrage)
    API_TOKEN_TTL_HOURS                  durée d'une session web (défaut 12)
    API_AUTH_DISABLED=1                  coupe l'authentification : développement local UNIQUEMENT
    API_CORS_ORIGINS                     origines autorisées en plus du développement local (séparées par des virgules)
    API_BEHIND_PROXY=1                   l'API est derrière un reverse proxy : l'IP du client est lue dans X-Forwarded-For

  Notifications par e-mail (alertes d'anomalies détectées)
    SMTP_HOST, SMTP_PORT                 serveur de messagerie (relais de l'entreprise ou service externe)
    SMTP_SECURITY                        starttls (défaut) | ssl | none
    SMTP_USER, SMTP_PASSWORD             identifiants (laisser vides si le relais accepte les envois sans authentification)
    SMTP_FROM                            adresse d'expédition (défaut : SMTP_USER)
    ALERT_EMAIL_TO                       destinataires, séparés par des virgules (vide = aucune alerte envoyée)
    ALERT_MIN_SEVERITY                   gravité minimale pour déclencher un e-mail (défaut : critical)
    ALERT_MAX_AGE_HOURS                  âge maximum (en heures) d'une alerte en attente avant abandon (défaut : 24)

  Détection automatique (service « detector »)
    DETECTION_MODES                      modes analysés (défaut : Production)
    DETECTION_INTERVAL_MINUTES           délai entre deux analyses (défaut : 60)
    DETECTION_USE_ML=0                   désactive l'Isolation Forest (règles + z-score seulement)

  Divers
    APP_TIMEZONE                         fuseau d'affichage des dates (défaut Africa/Douala)
    LOG_LEVEL                            DEBUG | INFO | WARNING | ERROR
"""
from functools import lru_cache

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict

from .domain import MODES, SEVERITIES


def _split(value):
    """'a, b ,,c' -> ('a', 'b', 'c') : liste fournie dans une variable d'environnement."""
    return tuple(item.strip() for item in (value or "").split(",") if item.strip())


class Settings(BaseSettings):
    """Paramètres validés au démarrage. Un fichier .env local est lu s'il existe (développement)."""

    model_config = SettingsConfigDict(env_file=".env", env_file_encoding="utf-8", extra="ignore",
                                      populate_by_name=True, frozen=True)

    app_name: str = "Supervision M3 - Portail Fournisseur"
    version: str = "1.0.0"

    # --- Base de données ---
    db_host: str = Field("localhost", alias="DB_HOST")
    db_port: int = Field(5432, alias="DB_PORT")
    db_name: str = Field("supervision", alias="DB_NAME")
    db_user: str = Field("supervision_api", alias="DB_USER")
    db_password: str = Field("", alias="DB_PASSWORD")

    # --- Accès à l'API ---
    read_key: str = Field("", alias="API_READ_KEY")
    admin_key: str = Field("", alias="API_ADMIN_KEY")
    auth_disabled: bool = Field(False, alias="API_AUTH_DISABLED")
    cors_origins_raw: str = Field("", alias="API_CORS_ORIGINS")
    behind_proxy: bool = Field(False, alias="API_BEHIND_PROXY")
    portal_login_id: str = Field("", alias="PORTAL_LOGIN_ID")
    portal_login_secret: str = Field("", alias="PORTAL_LOGIN_SECRET")
    portal_readonly_id: str = Field("", alias="PORTAL_READONLY_ID")
    portal_readonly_secret: str = Field("", alias="PORTAL_READONLY_SECRET")
    token_secret: str = Field("", alias="API_TOKEN_SECRET")
    token_ttl_hours: int = Field(12, alias="API_TOKEN_TTL_HOURS", ge=1, le=168)

    # --- Notifications ---
    smtp_host: str = Field("", alias="SMTP_HOST")
    smtp_port: int = Field(587, alias="SMTP_PORT")
    smtp_security: str = Field("starttls", alias="SMTP_SECURITY")
    smtp_user: str = Field("", alias="SMTP_USER")
    smtp_password: str = Field("", alias="SMTP_PASSWORD")
    smtp_from: str = Field("", alias="SMTP_FROM")
    alert_email_to_raw: str = Field("", alias="ALERT_EMAIL_TO")
    alert_min_severity: str = Field("critical", alias="ALERT_MIN_SEVERITY")
    alert_max_age_hours: int = Field(24, alias="ALERT_MAX_AGE_HOURS", ge=1)

    # --- Détection automatique ---
    detection_modes_raw: str = Field("Production", alias="DETECTION_MODES")
    detection_interval_minutes: int = Field(60, alias="DETECTION_INTERVAL_MINUTES", ge=1)
    detection_use_ml: bool = Field(True, alias="DETECTION_USE_ML")

    # --- Divers ---
    timezone: str = Field("Africa/Douala", alias="APP_TIMEZONE")
    log_level: str = Field("INFO", alias="LOG_LEVEL")

    default_page_size: int = 50
    max_page_size: int = 500

    # Propriétés calculées : transforment les listes « texte » de l'environnement en tuples exploitables.
    @property
    def cors_origins(self):
        return _split(self.cors_origins_raw)

    @property
    def alert_recipients(self):
        return _split(self.alert_email_to_raw)

    @property
    def detection_modes(self):
        """Modes à analyser automatiquement ; les valeurs inconnues sont ignorées plutôt que de planter le service."""
        return tuple(m for m in _split(self.detection_modes_raw) if m in MODES)

    @property
    def mail_sender(self):
        return self.smtp_from or self.smtp_user

    @property
    def mail_enabled(self):
        """Vrai si un serveur SMTP et au moins un destinataire sont configurés."""
        return bool(self.smtp_host and self.alert_recipients and self.mail_sender)

    @property
    def placeholder_secrets(self):
        """Noms des secrets laissés à la valeur d'exemple de .env.example (« CHANGER_... ») : oubli de configuration."""
        candidates = {"DB_PASSWORD": self.db_password, "PORTAL_LOGIN_SECRET": self.portal_login_secret,
                      "PORTAL_READONLY_SECRET": self.portal_readonly_secret, "API_TOKEN_SECRET": self.token_secret,
                      "SMTP_PASSWORD": self.smtp_password}
        return tuple(name for name, value in candidates.items() if value.startswith("CHANGER_"))

    @property
    def alert_severity_valid(self):
        return self.alert_min_severity in SEVERITIES


@lru_cache
def get_settings():
    """Instance unique, mise en cache. Les tests appellent get_settings.cache_clear() après avoir changé l'environnement."""
    return Settings()