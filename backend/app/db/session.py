"""
session.py : accès PostgreSQL par un pool de connexions (psycopg2).

Pas d'ORM : les vues SQL (v_anomalies, v_flow_health...) constituent déjà la couche de lecture, et chaque requête est
paramétrée (aucune valeur n'est jamais collée dans le texte SQL : protection contre l'injection SQL).

Transactions :
  - routes de LECTURE : rien à faire, la transaction est annulée quand la connexion retourne au pool ;
  - routes d'ÉCRITURE : appeler explicitement cur.connection.commit().
"""
import threading

from psycopg2.extras import RealDictCursor
from psycopg2.pool import ThreadedConnectionPool

from ..core.config import get_settings

_pool = None
_lock = threading.Lock()


def connection_kwargs(settings=None):
    """Paramètres de connexion PostgreSQL (partagés par le pool de l'API et par le détecteur)."""
    s = settings or get_settings()
    return dict(host=s.db_host, port=s.db_port, dbname=s.db_name, user=s.db_user,
                password=s.db_password or None,      # None : psycopg2 retombe sur PGPASSWORD / pgpass
                connect_timeout=5,
                options="-c statement_timeout=30000")  # aucune requête de l'API ne doit durer plus de 30 s


def init_pool(minconn=1, maxconn=5):
    """Crée le pool à la première utilisation (verrou : plusieurs requêtes peuvent arriver en même temps)."""
    global _pool
    with _lock:
        if _pool is None:
            _pool = ThreadedConnectionPool(minconn, maxconn, **connection_kwargs())
    return _pool


def close_pool():
    global _pool
    with _lock:
        if _pool is not None:
            _pool.closeall()
            _pool = None


def get_cursor():
    """Dépendance FastAPI : un curseur (lignes sous forme de dictionnaires) par requête."""
    pool = init_pool()
    conn = pool.getconn()
    try:
        with conn.cursor(cursor_factory=RealDictCursor) as cur:
            yield cur
    finally:
        pool.putconn(conn)      # putconn annule toute transaction restée ouverte
