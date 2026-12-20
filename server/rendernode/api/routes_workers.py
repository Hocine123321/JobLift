"""Worker registration, presence and status endpoints."""

from __future__ import annotations

from fastapi import APIRouter, Depends, Request

from ..errors import ApiError
from ..db import now
from ..schemas import WorkerHeartbeatRequest, WorkerRegisterRequest
from ..serializers import iso, server_info, worker_to_dict
from .deps import Caller, require_any, require_worker

router = APIRouter()


@router.post("/workers/register")
def register_worker(
    request: Request, body: WorkerRegisterRequest, caller: Caller = Depends(require_worker)
) -> dict:
    return request.app.state.workers.register(caller.worker, body)


@router.post("/workers/heartbeat")
def heartbeat_worker(
    request: Request, body: WorkerHeartbeatRequest, caller: Caller = Depends(require_worker)
) -> dict:
    state = request.app.state
    worker = caller.worker
    worker = state.workers.update_presence(worker["id"], body)
    lease = state.jobs.heartbeat_lease(
        worker["id"], body.current_job_id, body.lease_token, body.availability
    )
    worker = state.workers.get(worker["id"])
    timestamp = now()
    return {
        "server_time": iso(timestamp),
        "worker": worker_to_dict(
            worker,
            now_ts=timestamp,
            offline_after_seconds=state.settings.offline_after_seconds,
        ),
        "lease": lease,
    }


@router.get("/workers/me")
def authenticated_worker(
    request: Request, caller: Caller = Depends(require_worker)
) -> dict:
    """Confirm a stored worker token and return the server descriptor."""

    state = request.app.state
    worker = state.workers.get(caller.worker["id"])
    if worker is None:
        raise ApiError(401, "WORKER_UNAUTHORIZED", "worker token is no longer recognised")
    return {
        "worker": worker_to_dict(
            worker,
            now_ts=now(),
            offline_after_seconds=state.settings.offline_after_seconds,
        ),
        "server": server_info(state.settings, state.pairing.server_id),
    }


@router.get("/workers/status")
def workers_status(request: Request, caller: Caller = Depends(require_any)) -> dict:
    return request.app.state.workers.status_payload()
