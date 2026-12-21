"""HTTP API for the PC-side agent and SDK: uploads, jobs, outputs."""

from __future__ import annotations

import asyncio
import time
from pathlib import Path

import anyio
from fastapi import APIRouter, Depends, Request, Response

from ..errors import ApiError
from ..schemas import InputUploadInitRequest, JobCreateRequest, ServeExtendRequest
from ..security import sanitize_filename
from ..storage.files import file_stream_response
from ..storage.media import OUTPUT_MEDIA_TYPES
from .deps import Caller, read_chunk_body, require_agent, require_any

router = APIRouter()

TERMINAL = ("completed", "failed", "canceled")


# --------------------------------------------------------------------- input uploads


@router.post("/uploads/inputs", status_code=201)
def init_input_upload(
    request: Request, body: InputUploadInitRequest, caller: Caller = Depends(require_agent)
) -> dict:
    state = request.app.state
    if body.size_bytes > state.settings.max_input_bytes:
        raise ApiError(413, "INPUT_TOO_LARGE", "input is larger than max_input_bytes")
    filename = sanitize_filename(body.filename, fallback="input.mp4")
    with state.db.transaction() as connection:
        upload = state.uploads.create(
            connection,
            kind="input",
            filename=filename,
            expected_size=body.size_bytes,
            expected_sha256=body.sha256,
        )
        return {"upload": state.uploads.status_payload(connection, upload)}


@router.get("/uploads/{upload_id}")
def get_input_upload(
    request: Request, upload_id: str, caller: Caller = Depends(require_agent)
) -> dict:
    state = request.app.state
    with state.db.read() as connection:
        upload = state.uploads.get(connection, upload_id)
        if upload is None or upload["kind"] != "input":
            raise ApiError(404, "UPLOAD_NOT_FOUND", "upload does not exist")
        return {"upload": state.uploads.status_payload(connection, upload)}


@router.put("/uploads/{upload_id}/chunks/{index}")
async def put_input_chunk(
    request: Request,
    upload_id: str,
    index: int,
    caller: Caller = Depends(require_agent),
) -> dict:
    state = request.app.state
    data = await read_chunk_body(request, state.settings.chunk_size)

    def work() -> dict:
        with state.db.transaction() as connection:
            upload = state.uploads.get(connection, upload_id)
            if upload is None or upload["kind"] != "input":
                raise ApiError(404, "UPLOAD_NOT_FOUND", "upload does not exist")
            if upload["state"] == "complete":
                raise ApiError(409, "UPLOAD_COMPLETE", "this upload is already finalised")
            if upload["state"] != "uploading":
                raise ApiError(409, "UPLOAD_FAILED", "this upload has failed; start a new one")
            state.jobs._write_chunk(connection, upload, index, data)
            updated = state.uploads.get(connection, upload_id)
            return {"upload": state.uploads.status_payload(connection, updated)}

    return await anyio.to_thread.run_sync(work)


@router.post("/uploads/{upload_id}/finalize")
def finalize_input_upload(
    request: Request, upload_id: str, caller: Caller = Depends(require_agent)
) -> dict:
    state = request.app.state
    upload = state.jobs.finalize_input_upload(upload_id)
    with state.db.read() as connection:
        fresh = state.uploads.get(connection, upload["id"])
        return {"upload": state.uploads.status_payload(connection, fresh)}


# --------------------------------------------------------------------- jobs


@router.post("/jobs", status_code=201)
def create_job(
    request: Request, body: JobCreateRequest, caller: Caller = Depends(require_agent)
) -> dict:
    services = request.app.state
    job = services.jobs.create_job(body)
    return services.jobs.public_job(job)


@router.get("/jobs")
def list_jobs(
    request: Request,
    state: str | None = None,
    worker_id: str | None = None,
    limit: int = 100,
    caller: Caller = Depends(require_any),
) -> dict:
    services = request.app.state
    limit = max(1, min(int(limit), 500))
    states = [item.strip() for item in state.split(",") if item.strip()] if state else None
    if caller.role == "worker":
        own = services.jobs.list_jobs(states=states, worker_id=caller.worker["id"], limit=limit)
        rows = {row["id"]: row for row in own}
        if states is None or "queued" in states:
            queued = services.jobs.list_jobs(states=["queued"], limit=limit)
            for row in queued:
                rows.setdefault(row["id"], row)
        ordered = sorted(rows.values(), key=lambda row: row["created_at"], reverse=True)[:limit]
    else:
        ordered = services.jobs.list_jobs(states=states, worker_id=worker_id, limit=limit)
    return {"jobs": services.jobs.public_jobs(ordered)}


@router.get("/jobs/{job_id}")
def get_job(request: Request, job_id: str, caller: Caller = Depends(require_any)) -> dict:
    services = request.app.state
    return services.jobs.public_job(services.jobs.get(job_id))


@router.get("/jobs/{job_id}/events")
def job_events(
    request: Request, job_id: str, caller: Caller = Depends(require_any)
) -> dict:
    return {"events": request.app.state.jobs.events(job_id)}


@router.get("/jobs/{job_id}/wait")
async def wait_job(
    request: Request,
    job_id: str,
    timeout: float = 30.0,
    caller: Caller = Depends(require_agent),
) -> dict:
    services = request.app.state
    deadline = time.monotonic() + min(max(0.0, timeout), 55.0)
    while True:
        job = services.jobs.get(job_id)
        if job["state"] in TERMINAL or time.monotonic() >= deadline:
            return services.jobs.public_job(job)
        await asyncio.sleep(0.2)


@router.post("/jobs/{job_id}/cancel")
def cancel_job(request: Request, job_id: str, caller: Caller = Depends(require_any)) -> dict:
    services = request.app.state
    worker_id = caller.worker["id"] if caller.role == "worker" else None
    job = services.jobs.cancel(job_id, worker_id=worker_id)
    return services.jobs.public_job(job)


@router.post("/jobs/{job_id}/retry", status_code=201)
def retry_job(request: Request, job_id: str, caller: Caller = Depends(require_any)) -> dict:
    services = request.app.state
    if caller.role == "worker":
        current = services.jobs.get(job_id)
        if current["worker_id"] not in (None, caller.worker["id"]):
            raise ApiError(403, "FORBIDDEN", "workers can only retry their own jobs")
    job = services.jobs.retry(job_id)
    return services.jobs.public_job(job)


@router.post("/jobs/{job_id}/serve/extend")
def extend_serve(
    request: Request,
    job_id: str,
    body: ServeExtendRequest,
    caller: Caller = Depends(require_any),
) -> dict:
    services = request.app.state
    worker_id = caller.worker["id"] if caller.role == "worker" else None
    job = services.jobs.extend_serve(job_id, body.seconds, worker_id=worker_id)
    return services.jobs.public_job(job)


@router.post("/jobs/{job_id}/serve/stop")
def stop_serve(
    request: Request, job_id: str, caller: Caller = Depends(require_any)
) -> dict:
    services = request.app.state
    worker_id = caller.worker["id"] if caller.role == "worker" else None
    job = services.jobs.stop_serve(job_id, worker_id=worker_id)
    return services.jobs.public_job(job)


@router.delete("/jobs/{job_id}", status_code=204)
def delete_job(request: Request, job_id: str, caller: Caller = Depends(require_agent)) -> Response:
    request.app.state.jobs.delete(job_id)
    return Response(status_code=204)


@router.get("/jobs/{job_id}/output")
def download_output(
    request: Request, job_id: str, caller: Caller = Depends(require_agent)
) -> Response:
    services = request.app.state
    row = services.jobs.get(job_id)
    if row["state"] != "completed":
        raise ApiError(
            409,
            "JOB_NOT_COMPLETED",
            f"job is {row['state']}; output is available only after completion",
            details={"state": row["state"]},
        )
    if not row["output_path"]:
        raise ApiError(410, "OUTPUT_EXPIRED", "the output for this job has been removed by retention")
    path = Path(str(row["output_path"]))
    if not path.is_file():
        raise ApiError(410, "OUTPUT_GONE", "the output file is missing from server storage")
    output_kind = str(row["output_kind"] or "mp4")
    return file_stream_response(
        path,
        filename=str(row["output_name"]),
        media_type=OUTPUT_MEDIA_TYPES.get(output_kind, "application/octet-stream"),
        range_header=request.headers.get("range"),
        etag=row["output_sha256"],
    )
