"""Health, pairing and pairing-code endpoints."""

from __future__ import annotations

from fastapi import APIRouter, Depends, Request

from ..db import now
from ..schemas import PairCodeRequest, PairCompleteRequest
from ..serializers import iso, server_info
from ..workers.service import get_server_id
from .deps import client_host, require_agent

router = APIRouter()


@router.get("/health")
def health(request: Request) -> dict:
    state = request.app.state
    return {
        "status": "ok",
        "version": state.settings.version,
        "protocol_version": state.settings.protocol_version,
        "server_name": state.settings.server_name,
        "server_id": get_server_id(state.db),
        "time": iso(now()),
    }


@router.post("/pair/codes")
def create_pair_code(
    request: Request, body: PairCodeRequest | None = None, caller=Depends(require_agent)
) -> dict:
    ttl = body.ttl_seconds if body is not None else None
    return request.app.state.pairing.create_code(ttl)


@router.post("/pair/complete")
def complete_pair(request: Request, body: PairCompleteRequest) -> dict:
    return request.app.state.pairing.complete(body, client_host(request))


@router.get("/server/info")
def info(request: Request) -> dict:
    state = request.app.state
    return server_info(state.settings, get_server_id(state.db))
