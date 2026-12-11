"""auth.py : connexion à l'interface web (échange identifiant + mot de passe contre un jeton de session)."""
from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, Field

from ..core.config import get_settings
from ..core.security import (Identity, authenticate_portal_user, client_ip, current_identity, issue_token,
                             login_throttle)

router = APIRouter(prefix="/auth", tags=["auth"])


class LoginIn(BaseModel):
    login_id: str = Field(..., min_length=1, max_length=128)
    password: str = Field(..., min_length=1, max_length=256)


class LoginOut(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expires_at: str
    user: str
    role: str


class MeOut(BaseModel):
    user: str
    role: str


@router.post("/login", response_model=LoginOut, summary="Connexion à l'interface de supervision")
def login(body: LoginIn, request: Request):
    """
    Échange un identifiant et un mot de passe contre un jeton à placer dans « Authorization: Bearer ».
    Après 5 échecs en 5 minutes depuis une même adresse, les tentatives suivantes sont refusées (429).
    """
    settings = get_settings()
    if not (settings.portal_login_secret or settings.portal_readonly_secret):
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE,
                            "Connexion non configurée : définir PORTAL_LOGIN_ID et PORTAL_LOGIN_SECRET")

    ip = client_ip(request, settings)
    if login_throttle.is_blocked(ip):
        raise HTTPException(status.HTTP_429_TOO_MANY_REQUESTS,
                            "Trop de tentatives échouées. Réessayez dans quelques minutes.",
                            headers={"Retry-After": "300"})

    identity = authenticate_portal_user(body.login_id, body.password, settings)
    if identity is None:
        login_throttle.record_failure(ip)
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Identifiant ou mot de passe incorrect")

    login_throttle.reset(ip)
    token, expires = issue_token(identity, settings)
    return LoginOut(access_token=token, expires_at=expires.isoformat(), user=identity.name, role=identity.role)


@router.get("/me", response_model=MeOut, summary="Identité et rôle de l'appelant (valide aussi la session)")
def me(identity: Identity = Depends(current_identity)):
    return MeOut(user=identity.name, role=identity.role)
