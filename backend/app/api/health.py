"""health.py : l'API répond-elle ? la base aussi ? les migrations sont-elles appliquées ? (routes publiques)."""
from datetime import datetime, timezone

import psycopg2
import psycopg2.extras
from fastapi import APIRouter, HTTPException, status

from ..core.config import get_settings
from ..db.schema_check import missing_objects, schema_status
from ..db.session import init_pool

router = APIRouter(tags=["health"])


@router.get("/health", summary="L'API est vivante")
def health():
    """Sonde de vivacité : sert au HEALTHCHECK Docker et à toute supervision externe. Ne touche pas la base."""
    s = get_settings()
    return {"status": "ok", "app": s.app_name, "version": s.version, "time": datetime.now(timezone.utc)}


@router.get("/health/db", summary="La base répond et le schéma est complet")
def health_db():
    """Sonde de disponibilité : 503 si la base est injoignable ; « degraded » si des migrations manquent."""
    try:
        pool = init_pool()
        conn = pool.getconn()
        try:
            with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
                schema = schema_status(cur)
        finally:
            pool.putconn(conn)
    except psycopg2.Error as exc:
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "Base de données indisponible") from exc
    missing = missing_objects(schema)
    return {"status": "ok" if not missing else "degraded", "schema": schema, "manquants": missing}
