"""detection.py : historique des détections et déclenchement manuel d'une détection (administrateur)."""
from typing import Annotated

from fastapi import APIRouter, BackgroundTasks, HTTPException, Query, status

from ..core.config import get_settings
from ..models.event import FLOWS_WITH_ALL, Mode
from ..schemas.event import DetectionAccepted, DetectionRequest, MlRunOut
from ..services import detection_service, event_service
from .deps import AdminAccess, Cur, ReadAccess

router = APIRouter(prefix="/detection", tags=["detection"])


@router.get("/runs", response_model=list[MlRunOut], dependencies=[ReadAccess],
            summary="Historique des exécutions du détecteur (table ml_runs)")
def detection_runs(cur: Cur, mode: Mode | None = None, flow: str | None = None,
                   limit: Annotated[int, Query(ge=1, le=200)] = 50):
    return event_service.list_detection_runs(cur, mode=mode.value if mode else None, flow=flow, limit=limit)


@router.post("/run", response_model=DetectionAccepted, status_code=status.HTTP_202_ACCEPTED,
             dependencies=[AdminAccess],
             summary="Lancer le détecteur en tâche de fond (règles + z-score + Isolation Forest)")
def run_detection(body: DetectionRequest, background: BackgroundTasks):
    """
    Répond tout de suite (202) et exécute l'analyse en arrière-plan. Un seul calcul à la fois : si une détection
    est déjà en cours, la demande est refusée (409). Les anomalies critiques nouvelles déclenchent un e-mail.
    """
    if body.flow not in FLOWS_WITH_ALL:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_ENTITY, f"Flux inconnu : {body.flow}")
    if not detection_service.try_acquire():
        raise HTTPException(status.HTTP_409_CONFLICT, "Une détection est déjà en cours")
    use_ml = get_settings().detection_use_ml if body.use_ml is None else body.use_ml
    background.add_task(detection_service.run_job, body.mode.value, body.flow, use_ml)
    return DetectionAccepted(status="started", mode=body.mode.value, flow=body.flow)
