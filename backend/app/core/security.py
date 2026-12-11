"""
security.py : authentification et autorisation de l'API.

DEUX façons de s'identifier (acceptées indifféremment sur toutes les routes protégées) :

  1. Clé d'API, en-tête « X-API-Key »            -> pour les machines (scripts, supervision tierce)
  2. Jeton de session, en-tête « Authorization: Bearer <jeton> »
                                                  -> pour l'interface web, obtenu par POST /api/v1/auth/login

DEUX niveaux de droits :
  read   : consulter événements, runs, anomalies
  admin  : clôturer / rouvrir une anomalie, lancer une détection (inclut « read »)

Principes de sécurité appliqués :
  - Fermé par défaut : si aucun moyen d'authentification n'est configuré et que API_AUTH_DISABLED n'est pas posé,
    les routes protégées répondent 503 au lieu de s'ouvrir par erreur.
  - Comparaisons de secrets en temps constant (hmac.compare_digest) : le temps de réponse ne révèle rien.
  - Jetons signés (HMAC-SHA256) avec expiration : aucun état serveur, aucun mot de passe stocké dans le navigateur.
  - Limitation des tentatives de connexion (anti force brute) par adresse IP.
"""
import hmac
import logging
import secrets
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Annotated

import jwt
from fastapi import Depends, Header, HTTPException, Request, status

from .config import Settings, get_settings

log = logging.getLogger("supervision.security")

ROLE_READ = "read"
ROLE_ADMIN = "admin"
_JWT_ALGORITHM = "HS256"

# Secret de signature utilisé quand API_TOKEN_SECRET n'est pas défini : tiré au hasard à chaque démarrage du processus.
# Conséquence : les sessions web sont invalidées à chaque redémarrage (acceptable) ; définir API_TOKEN_SECRET les conserve.
_EPHEMERAL_SECRET = secrets.token_urlsafe(48)


def _equal(candidate, secret):
    """Comparaison en temps constant ; un secret vide n'est jamais valide."""
    return bool(secret) and bool(candidate) and hmac.compare_digest(candidate.encode("utf-8"), secret.encode("utf-8"))


# --------------------------------------------------------------------------------------------------
# Clés d'API (clients machine)
# --------------------------------------------------------------------------------------------------
def role_for_key(key, settings):
    """Retourne 'admin', 'read' ou None selon la clé d'API présentée."""
    if not key:
        return None
    if _equal(key, settings.admin_key):
        return ROLE_ADMIN
    if _equal(key, settings.read_key):
        return ROLE_READ
    return None


# --------------------------------------------------------------------------------------------------
# Comptes de l'interface web et jetons de session
# --------------------------------------------------------------------------------------------------
@dataclass(frozen=True)
class Identity:
    """Qui fait la requête : un nom (pour la traçabilité) et un rôle."""
    name: str
    role: str


def authenticate_portal_user(login_id, password, settings):
    """
    Vérifie un couple identifiant / mot de passe de l'interface web.
    Retourne une Identity, ou None si les identifiants sont faux.
    Les DEUX comparaisons sont toujours évaluées (pas de sortie anticipée qui trahirait si l'identifiant existe).
    """
    accounts = (
        (settings.portal_login_id, settings.portal_login_secret, ROLE_ADMIN),
        (settings.portal_readonly_id, settings.portal_readonly_secret, ROLE_READ),
    )
    found = None
    for account_id, account_secret, role in accounts:
        id_ok = _equal(login_id.strip(), account_id)
        pwd_ok = _equal(password, account_secret)
        if id_ok and pwd_ok and found is None:
            found = Identity(name=account_id, role=role)
    return found


def _signing_secret(settings):
    return settings.token_secret or _EPHEMERAL_SECRET


def issue_token(identity, settings):
    """Crée un jeton de session signé. Retourne (jeton, date d'expiration)."""
    now = datetime.now(timezone.utc)
    expires = now + timedelta(hours=settings.token_ttl_hours)
    payload = {"sub": identity.name, "role": identity.role, "iat": now, "exp": expires}
    return jwt.encode(payload, _signing_secret(settings), algorithm=_JWT_ALGORITHM), expires


def decode_token(token, settings):
    """Retourne l'Identity portée par un jeton valide, sinon None (jeton falsifié, expiré, mal formé)."""
    try:
        claims = jwt.decode(token, _signing_secret(settings), algorithms=[_JWT_ALGORITHM],
                            options={"require": ["exp", "sub", "role"]})
    except jwt.PyJWTError:
        return None
    if claims["role"] not in (ROLE_READ, ROLE_ADMIN):
        return None
    return Identity(name=str(claims["sub"]), role=claims["role"])


# --------------------------------------------------------------------------------------------------
# Dépendances FastAPI : à placer sur les routes (dependencies=[...])
# --------------------------------------------------------------------------------------------------
SettingsDep = Annotated[Settings, Depends(get_settings)]
KeyHeader = Annotated[str | None, Header(alias="X-API-Key")]
AuthHeader = Annotated[str | None, Header(alias="Authorization")]


def _authenticate(x_api_key, authorization, settings):
    """Détermine l'identité de l'appelant ou lève 401 / 503."""
    if settings.auth_disabled:
        return Identity(name="dev-local", role=ROLE_ADMIN)

    portal_configured = bool(settings.portal_login_secret or settings.portal_readonly_secret)
    if not (settings.read_key or settings.admin_key or portal_configured):
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE,
                            "Authentification non configurée : définir API_READ_KEY / API_ADMIN_KEY "
                            "et/ou PORTAL_LOGIN_ID / PORTAL_LOGIN_SECRET")

    # Jeton de session (interface web)
    if authorization and authorization.lower().startswith("bearer "):
        identity = decode_token(authorization[7:].strip(), settings)
        if identity:
            return identity

    # Clé d'API (clients machine)
    role = role_for_key(x_api_key, settings)
    if role:
        return Identity(name="api-key", role=role)

    raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Authentification absente ou invalide",
                        headers={"WWW-Authenticate": "Bearer"})


def current_identity(settings: SettingsDep, x_api_key: KeyHeader = None, authorization: AuthHeader = None):
    """Dépendance : identité de l'appelant (tout rôle confondu)."""
    return _authenticate(x_api_key, authorization, settings)


def require_read(settings: SettingsDep, x_api_key: KeyHeader = None, authorization: AuthHeader = None):
    """Dépendance : droit de lecture (donc aussi accepté pour un administrateur)."""
    return _authenticate(x_api_key, authorization, settings)


def require_admin(settings: SettingsDep, x_api_key: KeyHeader = None, authorization: AuthHeader = None):
    """Dépendance : droit d'administration (clôturer une anomalie, lancer une détection)."""
    identity = _authenticate(x_api_key, authorization, settings)
    if identity.role != ROLE_ADMIN:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "Droits d'administration requis")
    return identity


# --------------------------------------------------------------------------------------------------
# Anti force brute sur la connexion
# --------------------------------------------------------------------------------------------------
class LoginThrottle:
    """
    Limite le nombre d'ÉCHECS de connexion par clé (ici : l'adresse IP) sur une fenêtre glissante.
    En mémoire : suffisant pour un seul processus API (c'est le déploiement prévu).
    """

    def __init__(self, max_failures=5, window_seconds=300):
        self.max_failures = max_failures
        self.window = window_seconds
        self._failures = {}
        self._lock = threading.Lock()

    def _recent(self, key, now):
        recent = [t for t in self._failures.get(key, []) if now - t < self.window]
        self._failures[key] = recent
        return recent

    def is_blocked(self, key):
        with self._lock:
            return len(self._recent(key, time.monotonic())) >= self.max_failures

    def record_failure(self, key):
        with self._lock:
            now = time.monotonic()
            self._recent(key, now).append(now)

    def reset(self, key):
        with self._lock:
            self._failures.pop(key, None)


login_throttle = LoginThrottle()


def client_ip(request: Request, settings: Settings):
    """
    Adresse du client. Derrière un reverse proxy (API_BEHIND_PROXY=1), c'est la première adresse de X-Forwarded-For
    (le proxy de confiance la renseigne) ; sinon l'adresse de la connexion TCP. Ne jamais activer API_BEHIND_PROXY
    si l'API est joignable directement : un client pourrait alors falsifier l'en-tête pour contourner la limitation.
    """
    if settings.behind_proxy:
        forwarded = request.headers.get("x-forwarded-for", "")
        if forwarded:
            return forwarded.split(",")[0].strip()
    return request.client.host if request.client else "inconnu"
