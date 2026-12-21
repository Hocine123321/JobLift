"""Python SDK for PC-side agents that delegate video jobs to an iPhone worker.

Example::

    from rendernode import RenderNodeClient
    client = RenderNodeClient("http://192.168.1.100:8765")
    job = client.submit(input_file="video.mp4", codec="hevc",
                        resolution="1080p", quality="high")
    result = client.wait(job.id)
    print(result.output_file)
"""

from __future__ import annotations

import hashlib
import os
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

import httpx

DEFAULT_POLL_INTERVAL = 0.5
TERMINAL_STATES = ("completed", "failed", "canceled")
_TRANSIENT_STATUS = (502, 503, 504)


class RenderNodeError(Exception):
    """Base error for the SDK. ``code`` mirrors the server error code."""

    def __init__(
        self,
        message: str,
        *,
        status_code: int | None = None,
        code: str | None = None,
        details: Any = None,
    ) -> None:
        super().__init__(message)
        self.message = message
        self.status_code = status_code
        self.code = code
        self.details = details


class RenderNodeConnectionError(RenderNodeError):
    """The server could not be reached."""


class RenderNodeTimeoutError(RenderNodeError):
    """Waiting for a worker or a job timed out."""


class RenderNodeJobError(RenderNodeError):
    """A job ended in the failed or canceled state."""

    def __init__(self, job: "Job") -> None:
        error = job.error or {}
        message = error.get("message") or f"job {job.id} ended in state {job.state}"
        super().__init__(
            message,
            code=error.get("code") or ("CANCELED" if job.state == "canceled" else "JOB_FAILED"),
            details={"state": job.state, "job_id": job.id},
        )
        self.job = job
        self.job_id = job.id
        self.state = job.state
        self.error_code = error.get("code")
        self.error_message = error.get("message")


@dataclass
class Job:
    id: str
    state: str
    codec: str
    resolution: str
    progress: float
    stage: str
    raw: dict[str, Any] = field(repr=False)

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "Job":
        return cls(
            id=str(data["id"]),
            state=str(data["state"]),
            codec=str(data.get("codec", "")),
            resolution=str(data.get("resolution", "")),
            progress=float(data.get("progress") or 0.0),
            stage=str(data.get("stage", "")),
            raw=data,
        )

    def refresh(self, client: "RenderNodeClient") -> "Job":
        fresh = client.get_job(self.id)
        self.state = fresh.state
        self.progress = fresh.progress
        self.stage = fresh.stage
        self.raw = fresh.raw
        return self

    @property
    def error(self) -> dict[str, Any] | None:
        value = self.raw.get("error")
        return value if isinstance(value, dict) else None

    @property
    def job_type(self) -> str:
        return str(self.raw.get("job_type") or "")

    @property
    def output_name(self) -> str | None:
        output = self.raw.get("output") or {}
        return output.get("name")

    @property
    def output_size(self) -> int | None:
        output = self.raw.get("output") or {}
        return output.get("size_bytes")

    @property
    def output_sha256(self) -> str | None:
        output = self.raw.get("output") or {}
        return output.get("sha256")

    @property
    def output_url(self) -> str | None:
        output = self.raw.get("output") or {}
        return output.get("url")

    @property
    def worker_id(self) -> str | None:
        return self.raw.get("worker_id")

    @property
    def speed(self) -> float | None:
        return self.raw.get("speed")

    @property
    def eta_seconds(self) -> float | None:
        return self.raw.get("eta_seconds")

    @property
    def spec(self) -> dict[str, Any]:
        value = self.raw.get("spec")
        return value if isinstance(value, dict) else {}

    @property
    def output_kind(self) -> str:
        return str(self.raw.get("output_kind") or "mp4")

    @property
    def served_url(self) -> str | None:
        value = self.raw.get("served_url")
        return str(value) if value else None

    @property
    def queue_reason(self) -> str | None:
        value = self.raw.get("queue_reason")
        return str(value) if value else None

    @property
    def waiting_for_capability(self) -> str | None:
        value = self.raw.get("waiting_for_capability")
        return str(value) if value else None

    @property
    def serve_deadline(self) -> str | None:
        value = self.raw.get("serve_deadline")
        return str(value) if value else None

    @property
    def serve_stop_requested(self) -> bool:
        return bool(self.raw.get("serve_stop_requested", False))


@dataclass
class WorkerInfo:
    id: str
    name: str
    online: bool
    availability: str
    current_job_id: str | None
    thermal_state: str | None
    battery_level: float | None
    is_charging: bool | None
    raw: dict[str, Any] = field(repr=False)


@dataclass
class JobResult:
    """A job that completed on an iPhone worker and was downloaded to the PC."""

    job_id: str
    output_file: Path
    size_bytes: int
    sha256: str | None
    worker_id: str | None
    worker: bool = True
    job: dict[str, Any] | None = None


@dataclass
class LocalFallbackResult:
    """Output produced locally because no iPhone worker was available."""

    output_file: Path
    reason: str
    worker: bool = False
    job_id: str | None = None
    job: dict[str, Any] | None = None


def _file_sha256(path: str | Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


class RenderNodeClient:
    def __init__(
        self,
        base_url: str = "http://127.0.0.1:8765",
        token: str | None = None,
        *,
        timeout: float = 60.0,
        output_dir: str | Path | None = None,
        transport: httpx.BaseTransport | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.token = token or os.environ.get("RENDERNODE_API_TOKEN")
        self.output_dir = Path(output_dir) if output_dir else Path.cwd()
        headers = {"Accept": "application/json", "User-Agent": "rendernode-sdk/0.1"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        self._client = httpx.Client(
            base_url=self.base_url,
            headers=headers,
            timeout=httpx.Timeout(timeout, connect=5.0),
            transport=transport,
            follow_redirects=False,
        )

    # ------------------------------------------------------------------ plumbing

    def close(self) -> None:
        self._client.close()

    def __enter__(self) -> "RenderNodeClient":
        return self

    def __exit__(self, *exc_info: object) -> None:
        self.close()

    def _error_from_response(self, response: httpx.Response) -> RenderNodeError:
        code = None
        details = None
        message = response.text[:300] or f"HTTP {response.status_code}"
        try:
            payload = response.json()
            error = payload.get("error") if isinstance(payload, dict) else None
            if isinstance(error, dict):
                code = error.get("code")
                message = error.get("message") or message
                details = error.get("details")
        except ValueError:
            pass
        return RenderNodeError(
            f"{message} (HTTP {response.status_code})",
            status_code=response.status_code,
            code=code,
            details=details,
        )

    def _request(
        self,
        method: str,
        path: str,
        *,
        retries: int = 0,
        **kwargs: Any,
    ) -> httpx.Response:
        last_error: RenderNodeConnectionError | None = None
        for attempt in range(retries + 1):
            try:
                response = self._client.request(method, path, **kwargs)
            except httpx.TransportError as exc:
                last_error = RenderNodeConnectionError(
                    f"cannot reach RenderNode server at {self.base_url}: {exc}"
                )
                if attempt < retries:
                    time.sleep(min(2.0, 0.25 * (2**attempt)))
                    continue
                raise last_error from exc
            if response.status_code in _TRANSIENT_STATUS and attempt < retries:
                time.sleep(min(2.0, 0.25 * (2**attempt)))
                continue
            if response.status_code >= 400:
                raise self._error_from_response(response)
            return response
        raise last_error or RenderNodeError("request failed")

    def _json(self, method: str, path: str, *, retries: int = 0, **kwargs: Any) -> Any:
        response = self._request(method, path, retries=retries, **kwargs)
        if response.status_code == 204 or not response.content:
            return None
        return response.json()

    # ------------------------------------------------------------------ server / workers

    def health(self) -> dict[str, Any]:
        return self._json("GET", "/api/health")

    def workers(self) -> list[WorkerInfo]:
        payload = self._json("GET", "/api/workers/status")
        result: list[WorkerInfo] = []
        for item in payload.get("workers", []):
            result.append(
                WorkerInfo(
                    id=str(item["id"]),
                    name=str(item["name"]),
                    online=bool(item.get("online")),
                    availability=str(item.get("availability", "offline")),
                    current_job_id=item.get("current_job_id"),
                    thermal_state=item.get("thermal_state"),
                    battery_level=item.get("battery_level"),
                    is_charging=item.get("is_charging"),
                    raw=item,
                )
            )
        return result

    def available_worker(self) -> WorkerInfo | None:
        for worker in self.workers():
            if worker.online and worker.availability == "idle":
                return worker
        return None

    def has_available_worker(self) -> bool:
        return self.available_worker() is not None

    def wait_for_worker(self, timeout: float | None = 30.0, poll_interval: float = 1.0) -> WorkerInfo | None:
        """Return an idle online worker, or ``None`` once ``timeout`` elapses.

        ``timeout=0`` checks once; ``timeout=None`` waits indefinitely.
        """

        deadline = None if timeout is None else time.monotonic() + max(0.0, timeout)
        while True:
            worker = self.available_worker()
            if worker is not None:
                return worker
            if deadline is not None and time.monotonic() >= deadline:
                return None
            time.sleep(poll_interval)

    # ------------------------------------------------------------------ uploads

    def upload_input(
        self,
        path: str | Path,
        *,
        filename: str | None = None,
        on_progress: Callable[[int, int], None] | None = None,
        retries: int = 3,
    ) -> str:
        file_path = Path(path)
        if not file_path.is_file():
            raise RenderNodeError(f"input file does not exist: {file_path}", code="FILE_NOT_FOUND")
        size = file_path.stat().st_size
        if size <= 0:
            raise RenderNodeError("input file is empty", code="INVALID_INPUT")
        sha256 = _file_sha256(file_path)
        initial = self._json(
            "POST",
            "/api/uploads/inputs",
            json={"filename": filename or file_path.name, "size_bytes": size, "sha256": sha256},
            retries=retries,
        )
        upload = initial["upload"]
        upload_id = str(upload["upload_id"])
        chunk_size = int(upload["chunk_size"])
        chunk_count = int(upload["chunk_count"])
        sent = 0
        with file_path.open("rb") as handle:
            for index in range(chunk_count):
                data = handle.read(chunk_size)
                if not data:
                    raise RenderNodeError("input file ended before all chunks were read", code="FILE_CHANGED")
                self._json(
                    "PUT",
                    f"/api/uploads/{upload_id}/chunks/{index}",
                    content=data,
                    headers={"Content-Type": "application/octet-stream"},
                    retries=retries,
                )
                sent += len(data)
                if on_progress is not None:
                    on_progress(sent, size)
        finalized = self._json("POST", f"/api/uploads/{upload_id}/finalize", retries=retries)
        if not finalized["upload"].get("complete"):
            raise RenderNodeError("server did not mark the input upload complete", code="UPLOAD_FAILED")
        return upload_id

    # ------------------------------------------------------------------ jobs

    def submit(
        self,
        *,
        input_file: str | Path | None = None,
        input_upload_id: str | None = None,
        input_path: str | None = None,
        codec: str = "h264",
        job_type: str | None = None,
        resolution: str = "source",
        fps: int | str = "source",
        quality: str | None = None,
        video_bitrate_kbps: int | None = None,
        audio: dict[str, Any] | None = None,
        priority: int = 0,
        metadata: dict[str, Any] | None = None,
        output_name: str | None = None,
        require_hardware: bool = False,
        allow_upscale: bool = False,
        max_attempts: int = 2,
        on_upload_progress: Callable[[int, int], None] | None = None,
    ) -> Job:
        """Queue a job. Provide exactly one of ``input_file``, ``input_upload_id`` or ``input_path``."""

        provided = [value is not None for value in (input_file, input_upload_id, input_path)]
        if sum(provided) != 1:
            raise RenderNodeError(
                "provide exactly one of input_file, input_upload_id or input_path",
                code="VALIDATION_ERROR",
            )
        if input_file is not None:
            input_upload_id = self.upload_input(input_file, on_progress=on_upload_progress)
        if job_type is None:
            job_type = "hevc" if codec == "hevc" else "h264" if codec == "h264" else "transcode"
        payload: dict[str, Any] = {
            "job_type": job_type,
            "codec": codec,
            "resolution": resolution,
            "fps": fps,
            "priority": int(priority),
            "metadata": metadata or {},
            "require_hardware": bool(require_hardware),
            "allow_upscale": bool(allow_upscale),
            "max_attempts": int(max_attempts),
        }
        if input_upload_id is not None:
            payload["input_upload_id"] = input_upload_id
        if input_path is not None:
            payload["input_path"] = str(input_path)
        if quality is not None:
            payload["quality"] = quality
        if video_bitrate_kbps is not None:
            payload["video_bitrate_kbps"] = int(video_bitrate_kbps)
        if audio is not None:
            payload["audio"] = audio
        if output_name is not None:
            payload["output_name"] = output_name
        job = self._json("POST", "/api/jobs", json=payload, retries=0)
        return Job.from_dict(job)

    def submit_web_shot(
        self,
        url: str,
        *,
        width: int = 1280,
        height: int = 800,
        scale: float = 1.0,
        wait_ms: int = 1500,
        full_page: bool = False,
        format: str = "png",
        quality: int | None = None,
        actions: list[dict[str, Any]] | None = None,
        headers: dict[str, str] | None = None,
        cookies: list[dict[str, Any]] | None = None,
        capture_console: bool = False,
        capture_network: bool = False,
        output_name: str | None = None,
        priority: int = 0,
        metadata: dict[str, Any] | None = None,
        max_attempts: int = 2,
    ) -> Job:
        """Queue a screenshot of a web page, rendered by an iPhone worker."""

        spec: dict[str, Any] = {
            "url": url,
            "width": int(width),
            "height": int(height),
            "scale": scale,
            "wait_ms": int(wait_ms),
            "full_page": bool(full_page),
            "format": format,
        }
        if quality is not None:
            spec["quality"] = int(quality)
        if actions:
            spec["actions"] = list(actions)
        if headers:
            spec["headers"] = dict(headers)
        if cookies:
            spec["cookies"] = list(cookies)
        if capture_console:
            spec["capture_console"] = True
        if capture_network:
            spec["capture_network"] = True
        payload: dict[str, Any] = {
            "job_type": "web_shot",
            "spec": spec,
            "priority": int(priority),
            "metadata": metadata or {},
            "max_attempts": int(max_attempts),
        }
        if output_name is not None:
            payload["output_name"] = output_name
        job = self._json("POST", "/api/jobs", json=payload, retries=0)
        return Job.from_dict(job)

    def submit_serve(
        self,
        zip_file: str | Path | None = None,
        *,
        input_upload_id: str | None = None,
        serve_seconds: int = 600,
        port: int = 0,
        index: str = "index.html",
        token: str | None = None,
        output_name: str | None = None,
        on_upload_progress: Callable[[int, int], None] | None = None,
        priority: int = 0,
        metadata: dict[str, Any] | None = None,
        max_attempts: int = 2,
    ) -> Job:
        """Queue a job that serves a zipped site from the iPhone over LAN HTTP."""

        if (zip_file is None) == (input_upload_id is None):
            raise RenderNodeError(
                "provide exactly one of zip_file or input_upload_id",
                code="VALIDATION_ERROR",
            )
        if zip_file is not None:
            input_upload_id = self.upload_input(zip_file, on_progress=on_upload_progress)
        serve_spec: dict[str, Any] = {
            "serve_seconds": int(serve_seconds),
            "port": int(port),
            "index": index,
        }
        if token is not None:
            serve_spec["token"] = token
        payload: dict[str, Any] = {
            "job_type": "serve",
            "input_upload_id": input_upload_id,
            "spec": serve_spec,
            "priority": int(priority),
            "metadata": metadata or {},
            "max_attempts": int(max_attempts),
        }
        if output_name is not None:
            payload["output_name"] = output_name
        job = self._json("POST", "/api/jobs", json=payload, retries=0)
        return Job.from_dict(job)

    def submit_view(
        self,
        url: str,
        *,
        output_name: str | None = None,
        priority: int = 0,
        metadata: dict[str, Any] | None = None,
        max_attempts: int = 2,
    ) -> Job:
        """Queue a job that loads a page on the iPhone, lets a person look at it
        and captures screenshots into a ZIP."""

        payload: dict[str, Any] = {
            "job_type": "view",
            "url": url,
            "priority": int(priority),
            "metadata": metadata or {},
            "max_attempts": int(max_attempts),
        }
        if output_name is not None:
            payload["output_name"] = output_name
        job = self._json("POST", "/api/jobs", json=payload, retries=0)
        return Job.from_dict(job)

    def wait_for_served_url(
        self,
        job: str | Job,
        *,
        timeout: float | None = None,
        poll_interval: float = DEFAULT_POLL_INTERVAL,
    ) -> str:
        """Wait until a serve job reports the LAN URL the iPhone is serving."""

        job_id = job.id if isinstance(job, Job) else str(job)
        deadline = None if timeout is None else time.monotonic() + max(0.0, timeout)
        while True:
            current = self.get_job(job_id)
            if current.served_url:
                return current.served_url
            if current.state in ("failed", "canceled"):
                raise RenderNodeJobError(current)
            if current.state == "completed":
                raise RenderNodeError(
                    f"job {job_id} completed without reporting a served_url",
                    code="SERVED_URL_MISSING",
                    details={"job_id": job_id},
                )
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                raise RenderNodeTimeoutError(
                    f"job {job_id} did not report a served_url before timeout",
                    code="TIMEOUT",
                    details={"state": current.state, "job_id": job_id},
                )
            sleep_for = poll_interval if remaining is None else min(poll_interval, max(0.0, remaining))
            if sleep_for > 0:
                time.sleep(sleep_for)

    def get_job(self, job_id: str) -> Job:
        return Job.from_dict(self._json("GET", f"/api/jobs/{job_id}"))

    def job_events(self, job_id: str) -> list[dict[str, Any]]:
        """The job's attempt and state history, oldest event first."""

        payload = self._json("GET", f"/api/jobs/{job_id}/events")
        events = payload.get("events")
        return list(events) if isinstance(events, list) else []

    def extend_serve(self, job_id: str, seconds: int = 600) -> Job:
        """Give a running serve job more time; returns the updated job."""

        return Job.from_dict(
            self._json(
                "POST", f"/api/jobs/{job_id}/serve/extend", json={"seconds": int(seconds)}
            )
        )

    def stop_serve(self, job_id: str) -> Job:
        """Ask a running serve job to stop and return its access log."""

        return Job.from_dict(self._json("POST", f"/api/jobs/{job_id}/serve/stop"))

    def list_jobs(
        self,
        *,
        states: Iterable[str] | None = None,
        worker_id: str | None = None,
        limit: int = 100,
    ) -> list[Job]:
        params: dict[str, Any] = {"limit": int(limit)}
        state_list = list(states) if states else None
        if state_list:
            params["state"] = ",".join(state_list)
        if worker_id:
            params["worker_id"] = worker_id
        payload = self._json("GET", "/api/jobs", params=params)
        return [Job.from_dict(item) for item in payload.get("jobs", [])]

    def status(self, job_id: str) -> Job:
        return self.get_job(job_id)

    def wait(
        self,
        job: str | Job,
        *,
        timeout: float | None = None,
        poll_interval: float = DEFAULT_POLL_INTERVAL,
        on_progress: Callable[[Job], None] | None = None,
        dest: str | Path | None = None,
        delete_remote: bool = False,
    ) -> JobResult:
        """Wait for a job to finish, then download and verify its output.

        Raises ``RenderNodeJobError`` if the job fails or is canceled, and
        ``RenderNodeTimeoutError`` if ``timeout`` elapses first. A job is never
        reported as successful unless it reached ``completed`` and the
        downloaded bytes match the server's size and SHA-256.
        """

        job_id = job.id if isinstance(job, Job) else str(job)
        deadline = None if timeout is None else time.monotonic() + max(0.0, timeout)
        last_signature: tuple[Any, ...] | None = None
        deadline_hit = False
        while True:
            remaining = None if deadline is None else deadline - time.monotonic()
            if remaining is not None and remaining <= 0:
                deadline_hit = True
                break
            if on_progress is not None:
                current = self.get_job(job_id)
            else:
                wait_for = 20.0 if remaining is None else min(20.0, max(0.05, remaining))
                current = Job.from_dict(
                    self._json("GET", f"/api/jobs/{job_id}/wait", params={"timeout": wait_for})
                )
            if on_progress is not None:
                signature = (current.state, current.stage, round(current.progress, 3))
                if signature != last_signature:
                    last_signature = signature
                    on_progress(current)
            if current.state == "completed":
                break
            if current.state in ("failed", "canceled"):
                if on_progress is not None:
                    on_progress(current)
                raise RenderNodeJobError(current)
            if on_progress is not None:
                sleep_for = poll_interval if deadline is None else min(poll_interval, max(0.0, deadline - time.monotonic()))
                if sleep_for > 0:
                    time.sleep(sleep_for)
        if deadline_hit:
            current = self.get_job(job_id)
            if current.state not in TERMINAL_STATES:
                raise RenderNodeTimeoutError(
                    f"job {job_id} is still {current.state} ({current.progress:.0%}) after timeout",
                    code="TIMEOUT",
                    details={"state": current.state, "job_id": job_id},
                )
            if current.state != "completed":
                raise RenderNodeJobError(current)
        result = self.fetch(job_id, dest=dest)
        if delete_remote:
            try:
                self.delete_job(job_id)
            except RenderNodeError:
                pass
        return result

    def fetch(self, job_id: str, dest: str | Path | None = None, *, retries: int = 3) -> JobResult:
        """Download a completed job's output to disk, verifying size and SHA-256."""

        job = self.get_job(job_id)
        if job.state != "completed":
            raise RenderNodeError(
                f"job {job_id} is {job.state}, not completed",
                code="JOB_NOT_COMPLETED",
                details={"state": job.state},
            )
        output = job.raw.get("output") or {}
        if not output.get("available"):
            raise RenderNodeError(
                "the output file is no longer available on the server",
                code="OUTPUT_EXPIRED",
            )
        filename = str(output.get("name") or f"{job_id}.mp4")
        if dest is None:
            target = self.output_dir / filename
        else:
            candidate = Path(dest)
            target = candidate / filename if candidate.is_dir() or str(dest).endswith(("/", os.sep)) else candidate
        target.parent.mkdir(parents=True, exist_ok=True)
        partial = target.with_name(target.name + ".part")
        expected_size = output.get("size_bytes")
        expected_sha = output.get("sha256")
        last_error: RenderNodeConnectionError | None = None
        for attempt in range(retries + 1):
            try:
                digest = hashlib.sha256()
                written = 0
                with self._client.stream("GET", f"/api/jobs/{job_id}/output") as response:
                    if response.status_code >= 400:
                        response.read()
                        raise self._error_from_response(response)
                    with open(partial, "wb") as handle:
                        for block in response.iter_bytes(1024 * 1024):
                            if not block:
                                continue
                            handle.write(block)
                            digest.update(block)
                            written += len(block)
                        handle.flush()
                        os.fsync(handle.fileno())
                if expected_size is not None and written != int(expected_size):
                    raise RenderNodeError(
                        f"downloaded {written} bytes but server declared {expected_size}",
                        code="SIZE_MISMATCH",
                    )
                actual_sha = digest.hexdigest()
                if expected_sha and actual_sha != expected_sha:
                    raise RenderNodeError(
                        "downloaded output SHA-256 does not match the server's verified hash",
                        code="CHECKSUM_MISMATCH",
                        details={"expected": expected_sha, "actual": actual_sha},
                    )
                os.replace(partial, target)
                return JobResult(
                    job_id=job_id,
                    output_file=target,
                    size_bytes=written,
                    sha256=actual_sha,
                    worker_id=job.worker_id,
                    worker=True,
                    job=job.raw,
                )
            except httpx.TransportError as exc:
                last_error = RenderNodeConnectionError(
                    f"download from {self.base_url} failed: {exc}"
                )
                if attempt < retries:
                    time.sleep(min(2.0, 0.25 * (2**attempt)))
                    continue
                raise last_error from exc
        raise last_error or RenderNodeError("download failed")

    def cancel(self, job_id: str) -> Job:
        return Job.from_dict(self._json("POST", f"/api/jobs/{job_id}/cancel"))

    def retry(self, job_id: str) -> Job:
        return Job.from_dict(self._json("POST", f"/api/jobs/{job_id}/retry"))

    def delete_job(self, job_id: str) -> None:
        self._json("DELETE", f"/api/jobs/{job_id}")

    # ------------------------------------------------------------------ delegation

    def process_or_fallback(
        self,
        input_file: str | Path,
        *,
        fallback: Callable[..., str | Path] | None = None,
        worker_wait: float = 30.0,
        on_progress: Callable[[Job], None] | None = None,
        fallback_on_error: bool = False,
        dest: str | Path | None = None,
        **options: Any,
    ) -> JobResult | LocalFallbackResult:
        """Delegate to an iPhone worker, or run ``fallback`` locally when none is free.

        ``fallback`` is called as ``fallback(input_file, **options)`` and must
        return the path of the locally produced file. If the worker job fails
        and ``fallback_on_error`` is False (the default) the failure is raised;
        the caller never receives a fake success.
        """

        source = Path(input_file)
        worker = self.wait_for_worker(timeout=worker_wait)

        def run_fallback(reason: str) -> LocalFallbackResult:
            if fallback is None:
                raise RenderNodeError(
                    "no iPhone worker is available and no local fallback was provided",
                    code="NO_WORKER",
                    details={"reason": reason},
                )
            output = Path(fallback(source, **options))
            if not output.is_file() or output.stat().st_size <= 0:
                raise RenderNodeError(
                    f"local fallback did not produce an output file: {output}",
                    code="FALLBACK_FAILED",
                )
            return LocalFallbackResult(output_file=output, reason=reason)

        if worker is None:
            return run_fallback("no_worker")
        job_kwargs = dict(options)
        job_kwargs.pop("input_file", None)
        try:
            job = self.submit(input_file=source, **job_kwargs)
            return self.wait(job.id, on_progress=on_progress, dest=dest)
        except RenderNodeJobError:
            if fallback_on_error:
                return run_fallback("worker_failed")
            raise
        except RenderNodeConnectionError:
            raise
