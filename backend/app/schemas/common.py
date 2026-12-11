"""common.py : formes génériques partagées par plusieurs routes."""
from typing import Generic, TypeVar

from pydantic import BaseModel

T = TypeVar("T")


class Page(BaseModel, Generic[T]):
    """Une page de résultats : éléments + nombre total (pour paginer côté client)."""
    items: list[T]
    total: int
    limit: int
    offset: int
