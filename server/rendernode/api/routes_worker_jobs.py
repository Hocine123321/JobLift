"""HTTP API for the iPhone worker (leases, progress, output uploads)."""

from __future__ import annotations

import asyncio
import time

import anyio
from fastapi import APIRouter, Depends, Request, Response
from fastapi.responses import JSONResponse

from ..errors import ApiError
from ..schemas import (
    CompleteRequest,
    FailRequest,
    NextJobRequest,
    OutputUploadInitRequest,
    ProgressRequest,
    ReleaseRequest,
)
from ..serializers import job_to_dict
from ..storage.files import file_stream_response
from .deps import Caller, lease_token, read_chunk_body, require_worker

router = APIRouter(prefix="/jobs")


@router.get("/next")
async def next_job_get(
    request: Request,
    caller: Caller = Depends(require_worker),
) -> Response:
    """Alias for the suggested GET /api/jobs/next endpoint (no long poll)."""

    state = request.app.state
    payload = await anyio.to_thread.run_sync(state.jobs.claim_next, caller.worker["id"])
    if payload is None:
        return Response(status_code=204)
    return JSONResponse(payload)


@router.post("/next")
async def next_job(
    request: Request,
    body: NextJobRequest | None = None,
    caller: Caller = Depends(require_worker),
) -> Response:
    state = request.app.state
    wait = body.wait_seconds if body is not None else 0.0
    deadline = time.monotonic() + min(max(0.0, wait), state.settings.long_poll_max_seconds)
    while True:
        payload = await anyio.to_thread.run_sync(state.jobs.claim_next, caller.worker["id"])
        if payload is not None:
            return JSONResponse(payload)
        if time.monotonic() >= deadline:
            return Response(status_code=204)
        await asyncio.sleep(0.2)


@router.post("/{job_id}/ack")
def ack_job(
    request: Request, job_id: str, caller: Caller = Depends(require_worker)
) -> dict:
    state = request.app.state
    return state.jobs.ack(job_id, caller.worker["id"], lease_token(request))


@router.post("/{job_id}/progress")
def report_progress(
    request: Request,
    job_id: str,
    body: ProgressRequest,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    return state.jobs.progress(job_id, caller.worker["id"], lease_token(request), body)


@router.post("/{job_id}/fail")
def fail_job(
    request: Request,
    job_id: str,
    body: FailRequest,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    job = state.jobs.fail(job_id, caller.worker["id"], lease_token(request), body)
    return job_to_dict(job)


@router.post("/{job_id}/release")
def release_job(
    request: Request,
    job_id: str,
    body: ReleaseRequest,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    job = state.jobs.release(job_id, caller.worker["id"], lease_token(request), body)
    return job_to_dict(job)


@router.post("/{job_id}/complete")
def complete_job(
    request: Request,
    job_id: str,
    body: CompleteRequest,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    job = state.jobs.complete(job_id, caller.worker["id"], lease_token(request), body)
    return job_to_dict(job)


@router.get("/{job_id}/input")
def download_input(
    request: Request, job_id: str, caller: Caller = Depends(require_worker)
) -> Response:
    state = request.app.state
    row, path = state.jobs.input_for_worker(job_id, caller.worker["id"], lease_token(request))
    return file_stream_response(
        path,
        filename=str(row["input_name"]),
        media_type="video/mp4",
        range_header=request.headers.get("range"),
        etag=row["input_sha256"],
    )


@router.post("/{job_id}/output")
def init_output_upload(
    request: Request,
    job_id: str,
    body: OutputUploadInitRequest,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    return state.jobs.init_output_upload(job_id, caller.worker["id"], lease_token(request), body)


@router.get("/{job_id}/output/{upload_id}")
def output_upload_status(
    request: Request,
    job_id: str,
    upload_id: str,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    return state.jobs.get_output_upload(job_id, upload_id, caller.worker["id"])


@router.put("/{job_id}/output/{upload_id}/chunks/{index}")
async def upload_output_chunk(
    request: Request,
    job_id: str,
    upload_id: str,
    index: int,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    data = await read_chunk_body(request, state.settings.chunk_size)
    token = lease_token(request)
    worker_id = caller.worker["id"]
    return await anyio.to_thread.run_sync(
        lambda: state.jobs.put_output_chunk(job_id, upload_id, index, data, worker_id, token)
    )


@router.post("/{job_id}/output/{upload_id}/finalize")
def finalize_output_upload(
    request: Request,
    job_id: str,
    upload_id: str,
    caller: Caller = Depends(require_worker),
) -> dict:
    state = request.app.state
    return state.jobs.finalize_output_upload(
        job_id, upload_id, caller.worker["id"], lease_token(request)
    )
