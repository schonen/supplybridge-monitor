"""anomalies.py : consulter, résumer, clôturer et rouvrir les anomalies."""
from datetime import date, datetime
from typing import Annotated

from fastapi import APIRouter, HTTPException, Query, status

from ..models.anomaly import AnomalyType, Severity, SortField, SortOrder
from ..models.event import Flow, Mode
from ..schemas.anomaly import AnomalyOut, DailyItem, ResolveIn, SummaryItem
from ..schemas.common import Page as PageOut
from ..services import anomaly_service
from .deps import AdminAccess, Cur, PageDep, ReadAccess, enum_value

router = APIRouter(prefix="/anomalies", tags=["anomalies"])

_UUID_PATTERN = r"^[0-9a-fA-F-]{36}$"


@router.get("", response_model=PageOut[AnomalyOut], dependencies=[ReadAccess],
            summary="Liste filtrable des anomalies (par défaut : les plus récentes en premier)")
def list_anomalies(cur: Cur, page: PageDep,
                   mode: Mode | None = None, flow: Flow | None = None,
                   severity: Annotated[Severity | None, Query(description="Gravité EXACTE")] = None,
                   severity_min: Annotated[Severity | None, Query(description="Cette gravité ET AU-DESSUS")] = None,
                   rule_name: str | None = None, anomaly_type: AnomalyType | None = None,
                   resolved: bool | None = None, since: datetime | None = None, until: datetime | None = None,
                   run_id: Annotated[str | None, Query(pattern=_UUID_PATTERN,
                                                       description="Anomalies d'un run précis")] = None,
                   sort: SortField = SortField.event_ts, order: SortOrder = SortOrder.desc):
    items, total = anomaly_service.list_anomalies(
        cur, mode=enum_value(mode), flow=enum_value(flow), severity=enum_value(severity),
        severity_min=enum_value(severity_min), rule_name=rule_name, anomaly_type=enum_value(anomaly_type),
        resolved=resolved, since=since, until=until, run_id=run_id, sort=sort.value, order=order.value,
        limit=page.limit, offset=page.offset)
    return PageOut[AnomalyOut](items=items, total=total, limit=page.limit, offset=page.offset)


@router.get("/summary", response_model=list[SummaryItem], dependencies=[ReadAccess],
            summary="Nombre d'anomalies par flux et par gravité (ouvertes par défaut)")
def summary(cur: Cur, mode: Mode | None = None, flow: Flow | None = None, open_only: bool = True):
    return anomaly_service.summary(cur, mode=enum_value(mode), flow=enum_value(flow), open_only=open_only)


@router.get("/daily", response_model=list[DailyItem], dependencies=[ReadAccess],
            summary="Anomalies par jour (date de l'incident), flux et gravité")
def daily(cur: Cur, mode: Mode | None = None, flow: Flow | None = None,
          since: date | None = None, until: date | None = None):
    return anomaly_service.daily(cur, mode=enum_value(mode), flow=enum_value(flow), since=since, until=until)


@router.get("/{anomaly_id}", response_model=AnomalyOut, dependencies=[ReadAccess], summary="Détail d'une anomalie")
def get_anomaly(anomaly_id: int, cur: Cur):
    row = anomaly_service.get_anomaly(cur, anomaly_id)
    if row is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Anomalie introuvable")
    return row


# Le droit d'administration est exigé dans `dependencies` (et non en paramètre) : FastAPI l'évalue AVANT d'ouvrir
# la connexion à la base, donc un appelant non autorisé reçoit 401/403 même si la base est indisponible.
@router.post("/{anomaly_id}/resolve", response_model=AnomalyOut, dependencies=[AdminAccess],
             summary="Clôturer une anomalie (qui, pourquoi)")
def resolve(anomaly_id: int, body: ResolveIn, cur: Cur):
    if anomaly_service.get_anomaly(cur, anomaly_id) is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Anomalie introuvable")
    row = anomaly_service.resolve(cur, anomaly_id, body.resolved_by, body.note)
    if row is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Anomalie déjà clôturée")
    return row


@router.post("/{anomaly_id}/reopen", response_model=AnomalyOut, summary="Rouvrir une anomalie clôturée",
             dependencies=[AdminAccess])
def reopen(anomaly_id: int, cur: Cur):
    if anomaly_service.get_anomaly(cur, anomaly_id) is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Anomalie introuvable")
    row = anomaly_service.reopen(cur, anomaly_id)
    if row is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "Anomalie déjà ouverte")
    return row
