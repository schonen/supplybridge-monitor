"""anomaly.py : formes des données d'anomalies échangées par l'API (validées par Pydantic)."""
from datetime import date, datetime
from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field

from .common import Page  # noqa: F401  (réexporté : les routes importent Page d'ici)


class AnomalyOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)
    anomaly_id: int
    mode: str
    flow: str
    anomaly_type: str
    rule_name: str
    severity: str
    severity_rank: int
    score: float | None = None
    description: str | None = None
    detected_at: datetime
    event_ts: datetime
    event_local_ts: datetime | None = None
    run_id: UUID
    event_id: UUID | None = None
    file_name: str | None = None
    resolved: bool
    resolved_at: datetime | None = None
    resolved_by: str | None = None
    resolution_note: str | None = None
    details: dict[str, Any] | None = None


class ResolveIn(BaseModel):
    resolved_by: str = Field(min_length=2, max_length=100, description="Qui clôture l'anomalie")
    note: str | None = Field(default=None, max_length=2000, description="Cause constatée, action menée")


class SummaryItem(BaseModel):
    flow: str
    severity: str
    n: int


class DailyItem(BaseModel):
    day_local: date
    flow: str
    severity: str
    n: int
    n_open: int
