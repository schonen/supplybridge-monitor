"""events.py : événements, exécutions (runs) et santé des flux. Lecture seule."""
from datetime import datetime
from typing import Annotated

from fastapi import APIRouter, Query

from ..models.event import EventType, Flow, Mode
from ..schemas.common import Page as PageOut
from ..schemas.event import EventOut, FlowHealthOut, RunOut
from ..services import event_service
from .deps import Cur, PageDep, ReadAccess, enum_value

router = APIRouter(dependencies=[ReadAccess])

_UUID_PATTERN = r"^[0-9a-fA-F-]{36}$"


@router.get("/events", response_model=PageOut[EventOut], tags=["events"],
            summary="Événements bruts (tentatives, débuts et fins de run)")
def get_events(cur: Cur, page: PageDep,
               mode: Mode | None = None, flow: Flow | None = None, event_type: EventType | None = None,
               run_id: Annotated[str | None, Query(pattern=_UUID_PATTERN)] = None,
               since: datetime | None = None, until: datetime | None = None):
    items, total = event_service.list_events(
        cur, mode=enum_value(mode), flow=enum_value(flow), event_type=enum_value(event_type), run_id=run_id,
        since=since, until=until, limit=page.limit, offset=page.offset)
    return PageOut[EventOut](items=items, total=total, limit=page.limit, offset=page.offset)


@router.get("/runs", response_model=PageOut[RunOut], tags=["events"],
            summary="Exécutions (un run = un début + une fin)")
def get_runs(cur: Cur, page: PageDep,
             mode: Mode | None = None, flow: Flow | None = None,
             status: Annotated[str | None, Query(description="ok, partiel, interrompu, erreur")] = None,
             since: datetime | None = None, until: datetime | None = None):
    items, total = event_service.list_runs(
        cur, mode=enum_value(mode), flow=enum_value(flow), status=status, since=since, until=until,
        limit=page.limit, offset=page.offset)
    return PageOut[RunOut](items=items, total=total, limit=page.limit, offset=page.offset)


@router.get("/flows", response_model=list[FlowHealthOut], tags=["flows"],
            summary="Santé de chaque flux : dernier run, retard, échecs sur 7 jours, anomalies ouvertes")
def get_flows(cur: Cur, mode: Mode | None = None, flow: Flow | None = None):
    return event_service.flow_health(cur, mode=enum_value(mode), flow=enum_value(flow))
