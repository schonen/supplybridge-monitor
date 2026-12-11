"""event.py : formes des événements, runs, santé des flux et exécutions du détecteur."""
from datetime import datetime
from typing import Any
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field

from ..models.event import Mode


class EventOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)
    event_id: UUID
    event_ts: datetime
    event_type: str
    run_id: UUID
    flow: str
    mode: str
    host: str | None = None
    status: str | None = None
    folder: str | None = None
    file_name: str | None = None
    file_size: int | None = None
    attempt: int | None = None
    attempt_duration_ms: int | None = None
    total_duration_ms: int | None = None
    error_message: str | None = None
    files_ok: int | None = None
    files_failed: int | None = None
    files_total: int | None = None
    rows: int | None = Field(default=None, description="Lignes du fichier exporté (flux SSIS)")


class RunOut(BaseModel):
    run_id: UUID
    flow: str
    mode: str
    host: str | None = None
    started_at: datetime
    ended_at: datetime | None = None
    status: str | None = None
    exit_code: int | None = None
    files_ok: int | None = None
    files_failed: int | None = None
    files_total: int | None = None
    total_duration_ms: int | None = None
    error_message: str | None = None


class FlowHealthOut(BaseModel):
    mode: str
    flow: str
    last_event_ts: datetime | None = None
    last_run_end_ts: datetime | None = None
    hours_since_last_run: float | None = None
    runs_7d: int
    runs_not_ok_7d: int
    anomalies_open: int
    anomalies_open_high: int


class MlRunOut(BaseModel):
    id: int
    started_at: datetime
    mode: str
    flow: str
    n_events: int | None = None
    n_rules: int | None = None
    n_zscore: int | None = None
    n_ml: int | None = None
    n_inserted: int | None = None
    duration_ms: int | None = None
    params: dict[str, Any] | None = None


class DetectionRequest(BaseModel):
    mode: Mode
    flow: str = Field(default="ALL", description="Un flux (RF, OA_PDF, FACTURES, OA_HEADS...) ou ALL")
    use_ml: bool | None = Field(default=None, description="Vide : réglage serveur DETECTION_USE_ML")


class DetectionAccepted(BaseModel):
    status: str
    mode: str
    flow: str
