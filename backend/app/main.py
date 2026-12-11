"""
main.py : point d'entrée de l'API (FastAPI).

Lancement local (depuis le dossier backend) :
    uvicorn app.main:app --host 127.0.0.1 --port 8000 --reload
Documentation interactive (Swagger) : http://127.0.0.1:8000/docs

En production, l'API tourne dans le conteneur « api » (voir docker-compose.yml) derrière le reverse proxy nginx :
le navigateur ne parle qu'à nginx (même origine), ce qui supprime les problèmes de CORS.
"""
import logging
from contextlib import asynccontextmanager

import psycopg2
import psycopg2.extras
from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from .api import anomalies, auth, detection, events, health
from .core.config import get_settings
from .core.logging import configure_logging
from .db.schema_check import missing_objects, schema_status
from .db.session import close_pool, init_pool

log = logging.getLogger("supervision.api")

API_PREFIX = "/api/v1"
# Origines du serveur de développement Vite : toujours autorisées. En production, tout passe par nginx (même origine).
DEV_ORIGINS = ("http://localhost:5173", "http://127.0.0.1:5173")


@asynccontextmanager
async def lifespan(app):
    """Au démarrage : avertit des mauvais réglages et vérifie la base SANS jamais empêcher l'API de démarrer."""
    settings = get_settings()
    configure_logging(settings.log_level)
    if settings.auth_disabled:
        log.warning("AUTHENTIFICATION DESACTIVEE (API_AUTH_DISABLED=1) : usage local uniquement")
    if settings.placeholder_secrets:
        log.error("Secrets laissés à la valeur d'exemple (CHANGER_...) : %s. Les remplacer dans .env avant toute mise en service.",
                  ", ".join(settings.placeholder_secrets))
    if not settings.token_secret:
        log.warning("API_TOKEN_SECRET non défini : les sessions web seront perdues à chaque redémarrage de l'API")
    if not settings.alert_severity_valid:
        log.warning("ALERT_MIN_SEVERITY='%s' est invalide ; la valeur 'critical' sera utilisée", settings.alert_min_severity)
    if settings.alert_recipients and not settings.mail_enabled:
        log.warning("ALERT_EMAIL_TO est défini mais SMTP_HOST ou l'adresse d'expédition manque : aucun e-mail ne partira")
    try:
        pool = init_pool()
        conn = pool.getconn()
        try:
            with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
                missing = missing_objects(schema_status(cur))
        finally:
            pool.putconn(conn)
        if missing:
            log.warning("Schéma incomplet, appliquer les migrations : %s", ", ".join(missing))
    except psycopg2.Error as exc:
        log.error("Base de données inaccessible au démarrage : %s", exc)
    yield
    close_pool()


def create_app():
    """Fabrique de l'application (utilisée aussi par les tests, qui en créent une par scénario)."""
    settings = get_settings()
    app = FastAPI(
        title=settings.app_name,
        version=settings.version,
        lifespan=lifespan,
        description="API de supervision des flux M3 / Portail Fournisseur : événements, anomalies, santé des flux.",
    )

    # CORS : seulement utile quand l'interface n'est PAS servie par le même nginx (développement, ou domaine séparé).
    origins = list(dict.fromkeys([*DEV_ORIGINS, *settings.cors_origins]))
    app.add_middleware(
        CORSMiddleware,
        allow_origins=origins,
        allow_credentials=False,                      # l'authentification passe par un en-tête, pas par des cookies
        allow_methods=["GET", "POST", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type", "X-API-Key"],
    )

    @app.exception_handler(psycopg2.OperationalError)
    async def db_unavailable(_: Request, exc: psycopg2.OperationalError):
        log.error("erreur base de données : %s", exc)
        return JSONResponse(status_code=503, content={"detail": "Base de données indisponible"})

    app.include_router(health.router)               # /health, /health/db : publics (sondes Docker et supervision)
    for router in (auth.router, events.router, anomalies.router, detection.router):
        app.include_router(router, prefix=API_PREFIX)
    return app


app = create_app()
