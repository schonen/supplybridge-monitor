"""deps.py : dépendances communes des routes (curseur, pagination, droits d'accès)."""
from typing import Annotated

from fastapi import Depends, Query

from ..core.config import get_settings
from ..core.security import require_admin, require_read
from ..db.session import get_cursor

Cur = Annotated[object, Depends(get_cursor)]       # curseur PostgreSQL de la requête
ReadAccess = Depends(require_read)                  # à placer dans dependencies=[...] d'une route
AdminAccess = Depends(require_admin)

_MAX_PAGE = get_settings().max_page_size
_DEFAULT_PAGE = get_settings().default_page_size


class Page:
    """Paramètres de pagination (?limit=50&offset=0), bornés pour protéger la base."""

    def __init__(self, limit: Annotated[int, Query(ge=1, le=_MAX_PAGE)] = _DEFAULT_PAGE,
                 offset: Annotated[int, Query(ge=0)] = 0):
        self.limit = limit
        self.offset = offset


PageDep = Annotated[Page, Depends()]


def enum_value(x):
    """Valeur texte d'un paramètre énuméré (ou None s'il est absent)."""
    return x.value if x is not None else None
