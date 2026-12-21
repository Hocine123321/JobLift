"""Job validation, queueing, leases and state transitions.

The PC server is the single source of truth. Every mutating worker call carries
the lease token handed out when the job was claimed; updates with a missing,
expired or stale lease are rejected with 410 so a suspended phone can never
complete a job that has already been reassigned.
"""

from __future__ import annotations

import os
import sqlite3
import uuid
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

from ..config import Settings
from ..db import Database, add_event, json_dumps, json_loads, now
from ..errors import ApiError
from ..mp4 import MP4ValidationError, validate_mp4_file
from ..schemas import (
    CompleteRequest,
    FailRequest,
    JobCreateRequest,
    OutputUploadInitRequest,
    ProgressRequest,
    ReleaseRequest,
)
from ..security import (
    contained_path,
    hash_secret,
    new_secret,
    safe_equal,
    sanitize_filename,
    validate_error_code,
    validate_hex_sha256,
)
from ..serializers import audio_from_row, decode_fps, iso, job_to_dict, job_to_worker_payload
from ..storage.files import compute_sha256
from ..storage.media import (
    MediaValidationError,
    validate_output_file,
    validate_zip_file,
)
from ..storage.uploads import UploadStore
from .validation import NormalizedSpec, normalize_job_request

ACTIVE_STATES = ("claimed", "processing", "uploading")
TERMINAL_STATES = ("completed", "failed", "canceled")


def _new_job_id() -> str:
    return uuid.uuid4().hex[:24]


def _retry_backoff(attempts: int) -> float:
    return float(min(60, 2 ** max(0, attempts)))


def _capabilities_can_run(capabilities: dict[str, Any], row: sqlite3.Row) -> bool:
    """Best-effort routing by the worker capabilities it advertised.

    The iPhone always re-validates a claimed job against the real media file
    and runtime encoder list; this filter simply avoids handing an H.264-only
    worker a HEVC or 4K job when another queued job would fit.
    """

    job_type = str(row["job_type"])
    if job_type == "web_shot":
        return bool(capabilities.get("supports_shot", False))
    if job_type == "serve":
        return bool(capabilities.get("supports_serve", False))
    if job_type == "view":
        return bool(capabilities.get("supports_view", False))

    codec = str(row["codec"])
    if codec == "copy":
        return bool(capabilities.get("supports_mux", False))
    codecs = capabilities.get("codecs")
    if not isinstance(codecs, dict):
        return False
    capability = codecs.get(codec)
    if not isinstance(capability, dict) or not capability.get("encode"):
        return False
    hardware_encode = bool(capability.get("hardware_encode"))
    if bool(row["require_hardware"]) and not hardware_encode:
        return False
    if bool(capabilities.get("hardware_only")) and not hardware_encode:
        return False
    resolution = str(row["resolution"])
    if resolution != "source":
        from .resolution import parse_resolution

        try:
            edges = parse_resolution(resolution).edges
        except ApiError:
            return False
        if edges is not None:
            long_edge, short_edge = edges
            max_long = capabilities.get("max_long_edge")
            max_short = capabilities.get("max_short_edge")
            if max_long is not None and long_edge > int(max_long):
                return False
            if max_short is not None and short_edge > int(max_short):
                return False
    return True


def _required_capability(row: sqlite3.Row) -> str:
    job_type = str(row["job_type"])
    if job_type == "web_shot":
        return "supports_shot"
    if job_type == "serve":
        return "supports_serve"
    if job_type == "view":
        return "supports_view"
    codec = str(row["codec"])
    if codec == "copy":
        return "supports_mux"
    if bool(row["require_hardware"]):
        return f"{codec} hardware encode"
    return f"{codec} encode"


class JobService:
    def __init__(self, settings: Settings, db: Database, uploads: UploadStore) -> None:
        self.settings = settings
        self.db = db
        self.uploads = uploads

    # ------------------------------------------------------------------ helpers

    def _get_or_404(self, connection: sqlite3.Connection, job_id: str) -> sqlite3.Row:
        row = connection.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
        if row is None:
            raise ApiError(404, "JOB_NOT_FOUND", "job does not exist")
        return row

    def _queue_diagnostic(
        self, connection: sqlite3.Connection, row: sqlite3.Row
    ) -> tuple[str | None, str | None]:
        """Explain why a queued job has not been claimed yet."""

        if row["state"] != "queued":
            return None, None
        needed = _required_capability(row)
        workers = connection.execute("SELECT * FROM workers").fetchall()
        capable: list[sqlite3.Row] = []
        for worker in workers:
            capabilities = json_loads(worker["capabilities_json"], {})
            if not _capabilities_can_run(capabilities, row):
                continue
            capable.append(worker)
        if not capable:
            return "waiting_for_capability", needed
        timestamp = now()
        online = [
            worker
            for worker in capable
            if timestamp - float(worker["last_seen_at"]) <= self.settings.offline_after_seconds
        ]
        if not online:
            return "waiting_for_worker_online", needed
        if all(str(worker["availability"]) == "paused" for worker in online):
            return "workers_paused", needed
        if all(str(worker["availability"]) == "busy" for worker in online):
            return "workers_busy", needed
        return None, needed

    def public_jobs(self, rows: list[sqlite3.Row]) -> list[dict[str, Any]]:
        queued = [row for row in rows if row["state"] == "queued"]
        diagnostics: dict[str, tuple[str | None, str | None]] = {}
        if queued:
            with self.db.read() as connection:
                for row in queued:
                    diagnostics[str(row["id"])] = self._queue_diagnostic(connection, row)
        views: list[dict[str, Any]] = []
        for row in rows:
            reason, needed = diagnostics.get(str(row["id"]), (None, None))
            views.append(
                job_to_dict(
                    row,
                    queue_reason=reason,
                    waiting_for_capability=needed,
                )
            )
        return views

    def public_job(self, row: sqlite3.Row) -> dict[str, Any]:
        return self.public_jobs([row])[0]

    def events(self, job_id: str) -> list[dict[str, Any]]:
        """The attempt and state history for one job, oldest first."""

        with self.db.read() as connection:
            self._get_or_404(connection, job_id)
            rows = connection.execute(
                "SELECT id, event_type, at, data_json FROM job_events WHERE job_id = ? ORDER BY id",
                (job_id,),
            ).fetchall()
        return [
            {
                "id": row["id"],
                "event_type": row["event_type"],
                "at": iso(row["at"]),
                "data": json_loads(row["data_json"], {}),
            }
            for row in rows
        ]

    def get(self, job_id: str) -> sqlite3.Row:
        with self.db.read() as connection:
            return self._get_or_404(connection, job_id)

    def _input_available(
        self, connection: sqlite3.Connection, row: sqlite3.Row
    ) -> tuple[bool, str | None, str | None]:
        """Check that a queued job's input is still usable before leasing it."""

        if row["input_kind"] == "url":
            return True, None, None
        if row["input_kind"] == "upload":
            upload = self.uploads.get(connection, str(row["input_upload_id"] or ""))
            if upload is None or upload["state"] != "complete":
                return False, "INPUT_GONE", "input upload is no longer available"
            path = self.uploads.blob_path(str(upload["id"]))
            if not path.is_file():
                return False, "INPUT_GONE", "input file is missing on the server"
            if path.stat().st_size != int(row["input_size"]):
                return False, "INPUT_CHANGED", "input file size no longer matches the job"
            return True, None, None
        path = Path(str(row["input_path"] or ""))
        if not path.is_file():
            return False, "INPUT_GONE", "input file is no longer present on the PC"
        try:
            stat = path.stat()
        except OSError:
            return False, "INPUT_GONE", "input file cannot be read on the PC"
        if int(stat.st_size) != int(row["input_size"]):
            return False, "INPUT_CHANGED", "input file size changed after the job was created"
        if row["input_mtime_ns"] is not None and int(stat.st_mtime_ns) != int(row["input_mtime_ns"]):
            return False, "INPUT_CHANGED", "input file modification time changed after the job was created"
        return True, None, None

    def _release_worker(self, connection: sqlite3.Connection, worker_id: str | None, job_id: str, ts: float) -> None:
        if not worker_id:
            return
        connection.execute(
            "UPDATE workers SET current_job_id = NULL, availability = 'idle', status = 'idle', "
            "updated_at = ? WHERE id = ? AND (current_job_id = ? OR current_job_id IS NULL)",
            (ts, worker_id, job_id),
        )

    def _require_lease(
        self,
        connection: sqlite3.Connection,
        job_id: str,
        worker_id: str,
        lease_token: str | None,
        allowed_states: tuple[str, ...],
    ) -> sqlite3.Row:
        row = self._get_or_404(connection, job_id)
        stored_hash = row["lease_token_hash"] or ""
        valid_token = bool(lease_token) and safe_equal(hash_secret(lease_token or ""), stored_hash)
        if row["worker_id"] != worker_id or not valid_token:
            raise ApiError(
                410,
                "LEASE_LOST",
                "this job is not leased to this worker any more",
                details={"state": row["state"]},
            )
        ts = now()
        if row["lease_expires_at"] is None or ts > float(row["lease_expires_at"]):
            raise ApiError(
                410,
                "LEASE_EXPIRED",
                "the lease for this job has expired",
                details={"state": row["state"]},
            )
        if row["state"] not in allowed_states:
            raise ApiError(
                409,
                "INVALID_STATE",
                f"job is {row['state']}; expected one of {', '.join(allowed_states)}",
                details={"state": row["state"]},
            )
        connection.execute(
            "UPDATE jobs SET lease_expires_at = ?, updated_at = ? WHERE id = ?",
            (ts + self.settings.lease_seconds, ts, job_id),
        )
        return row

    def _audio_json(self, spec: NormalizedSpec) -> str:
        return json_dumps(spec.audio)

    # ------------------------------------------------------------------ create

    def _default_output_name(self, input_name: str, codec: str, job_id: str) -> str:
        stem = sanitize_filename(input_name.rsplit(".", 1)[0] if "." in input_name else input_name)
        stem = stem[:60].strip(" ._") or "video"
        return f"{stem}_{codec}_{job_id[:6]}.mp4"

    def _host_stem(self, url: str, fallback: str = "site") -> str:
        host = urlsplit(url).hostname or fallback
        stem = sanitize_filename(host, fallback=fallback)[:60].strip(" ._")
        return stem or fallback

    def _web_output_name(self, url: str, output_kind: str) -> str:
        stem = self._host_stem(url)
        extension = ".jpg" if output_kind == "jpeg" else f".{output_kind}"
        return f"{stem}{extension}"

    def _serve_output_name(self, input_name: str) -> str:
        stem = sanitize_filename(
            input_name.rsplit(".", 1)[0] if "." in input_name else input_name,
            fallback="site",
        )
        stem = stem[:60].strip(" ._") or "site"
        return f"{stem}-access.json"

    def _resolve_input(
        self,
        connection: sqlite3.Connection,
        req: JobCreateRequest,
        spec: NormalizedSpec,
    ) -> dict[str, Any]:
        if req.job_type in ("web_shot", "view"):
            url = str(spec.spec.get("url") or "")
            if not url:
                raise ApiError(422, "VALIDATION_ERROR", "a web job needs a url")
            parsed = urlsplit(url)
            host = parsed.hostname or "web"
            path = parsed.path or "/"
            return {
                "input_kind": "url",
                "input_upload_id": None,
                "input_path": None,
                "input_name": f"{host}{path}"[:300],
                "input_size": 0,
                "input_sha256": None,
                "input_mtime_ns": None,
            }
        if req.input_upload_id:
            upload = self.uploads.get(connection, req.input_upload_id)
            if upload is None or upload["kind"] != "input":
                raise ApiError(422, "INPUT_NOT_FOUND", "input_upload_id does not name an input upload")
            if upload["state"] != "complete":
                raise ApiError(409, "INPUT_NOT_READY", "input upload is not finalised yet")
            if req.job_type == "serve" and not str(upload["filename"]).lower().endswith(".zip"):
                raise ApiError(422, "INVALID_INPUT", "a serve job needs a .zip input upload")
            blob = self.uploads.blob_path(str(upload["id"]))
            if not blob.is_file():
                raise ApiError(410, "INPUT_GONE", "input upload data is no longer stored")
            size = int(upload["expected_size"])
            if size > self.settings.max_input_bytes:
                raise ApiError(413, "INPUT_TOO_LARGE", "input is larger than max_input_bytes")
            return {
                "input_kind": "upload",
                "input_upload_id": str(upload["id"]),
                "input_path": None,
                "input_name": str(upload["filename"]),
                "input_size": size,
                "input_sha256": upload["actual_sha256"] or upload["expected_sha256"],
                "input_mtime_ns": None,
            }
        if not self.settings.allow_local_input:
            raise ApiError(
                403,
                "LOCAL_INPUT_DISABLED",
                "server-local input paths are disabled; upload the file or start the server "
                "with --allow-local-input",
            )
        try:
            resolved = contained_path(
                Path(req.input_path), self.settings.allowed_input_roots
            )
        except FileNotFoundError as exc:
            raise ApiError(422, "INPUT_NOT_FOUND", "input_path does not exist") from exc
        except PermissionError as exc:
            raise ApiError(403, "PATH_NOT_ALLOWED", "input_path is not readable") from exc
        if not resolved.is_file():
            raise ApiError(422, "INPUT_NOT_FOUND", "input_path is not a regular file")
        stat = resolved.stat()
        if stat.st_size <= 0:
            raise ApiError(422, "INVALID_INPUT", "input file is empty")
        if stat.st_size > self.settings.max_input_bytes:
            raise ApiError(413, "INPUT_TOO_LARGE", "input is larger than max_input_bytes")
        try:
            validate_mp4_file(resolved)
        except MP4ValidationError as exc:
            raise ApiError(422, "INVALID_INPUT", f"input is not a valid MP4: {exc.message}") from exc
        return {
            "input_kind": "local",
            "input_upload_id": None,
            "input_path": str(resolved),
            "input_name": resolved.name,
            "input_size": int(stat.st_size),
            "input_sha256": compute_sha256(resolved),
            "input_mtime_ns": int(stat.st_mtime_ns),
        }

    def create_job(self, req: JobCreateRequest, *, retry_of: str | None = None) -> sqlite3.Row:
        spec = normalize_job_request(req)
        ts = now()
        job_id = _new_job_id()
        with self.db.transaction() as connection:
            input_fields = self._resolve_input(connection, req, spec)
            if spec.output_name:
                output_name = spec.output_name
            elif spec.job_type == "web_shot":
                output_name = self._web_output_name(str(spec.spec["url"]), spec.output_kind)
            elif spec.job_type == "view":
                output_name = self._web_output_name(str(spec.spec["url"]), "zip")
            elif spec.job_type == "serve":
                output_name = self._serve_output_name(input_fields["input_name"])
            else:
                output_name = self._default_output_name(
                    input_fields["input_name"], spec.codec, job_id
                )
            connection.execute(
                """
                INSERT INTO jobs(
                    id, state, job_type, codec, resolution, fps, quality, video_bitrate_kbps,
                    audio_json, priority, max_attempts, attempts, require_hardware,
                    allow_upscale, metadata_json, spec_json, output_kind,
                    input_kind, input_upload_id, input_path, input_name, input_size,
                    input_sha256, input_mtime_ns, output_name,
                    progress, stage, stage_progress, cancel_requested, retry_of,
                    available_at, created_at, queued_at, updated_at
                ) VALUES (
                    ?, 'queued', ?, ?, ?, ?, ?, ?,
                    ?, ?, ?, 0, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?, ?, ?, ?, ?, ?,
                    0, 'queued', 0, 0, ?,
                    ?, ?, ?, ?
                )
                """,
                (
                    job_id,
                    spec.job_type,
                    spec.codec,
                    spec.resolution,
                    spec.fps,
                    spec.quality,
                    spec.video_bitrate_kbps,
                    self._audio_json(spec),
                    spec.priority,
                    spec.max_attempts,
                    1 if spec.require_hardware else 0,
                    1 if spec.allow_upscale else 0,
                    json_dumps(spec.metadata),
                    json_dumps(spec.spec),
                    spec.output_kind,
                    input_fields["input_kind"],
                    input_fields["input_upload_id"],
                    input_fields["input_path"],
                    input_fields["input_name"],
                    input_fields["input_size"],
                    input_fields["input_sha256"],
                    input_fields["input_mtime_ns"],
                    output_name,
                    retry_of,
                    ts,
                    ts,
                    ts,
                    ts,
                ),
            )
            add_event(connection, job_id, "created", {"retry_of": retry_of}, at=ts)
            return self._get_or_404(connection, job_id)

    def retry(self, job_id: str) -> sqlite3.Row:
        original = self.get(job_id)
        ts = now()
        new_id = _new_job_id()
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["input_kind"] == "url":
                input_fields = {
                    "input_kind": "url",
                    "input_upload_id": None,
                    "input_path": None,
                    "input_name": row["input_name"],
                    "input_size": row["input_size"],
                    "input_sha256": row["input_sha256"],
                    "input_mtime_ns": None,
                }
            elif row["input_kind"] == "upload":
                upload = self.uploads.get(connection, str(row["input_upload_id"]))
                if upload is None or upload["state"] != "complete":
                    raise ApiError(409, "INPUT_GONE", "the original input upload is no longer available")
                input_fields = {
                    "input_kind": "upload",
                    "input_upload_id": row["input_upload_id"],
                    "input_path": None,
                    "input_name": row["input_name"],
                    "input_size": row["input_size"],
                    "input_sha256": row["input_sha256"],
                    "input_mtime_ns": None,
                }
            else:
                if not self.settings.allow_local_input:
                    raise ApiError(403, "LOCAL_INPUT_DISABLED", "local inputs are disabled on this server")
                path = contained_path(Path(row["input_path"]), self.settings.allowed_input_roots)
                stat = path.stat()
                input_fields = {
                    "input_kind": "local",
                    "input_upload_id": None,
                    "input_path": str(path),
                    "input_name": path.name,
                    "input_size": int(stat.st_size),
                    "input_sha256": compute_sha256(path),
                    "input_mtime_ns": int(stat.st_mtime_ns),
                }
            connection.execute(
                """
                INSERT INTO jobs(
                    id, state, job_type, codec, resolution, fps, quality, video_bitrate_kbps,
                    audio_json, priority, max_attempts, attempts, require_hardware,
                    allow_upscale, metadata_json, spec_json, output_kind,
                    input_kind, input_upload_id, input_path, input_name, input_size,
                    input_sha256, input_mtime_ns, output_name,
                    progress, stage, stage_progress, cancel_requested, retry_of,
                    available_at, created_at, queued_at, updated_at
                ) VALUES (
                    ?, 'queued', ?, ?, ?, ?, ?, ?,
                    ?, ?, ?, 0, ?, ?,
                    ?, ?, ?,
                    ?, ?, ?, ?, ?, ?, ?, ?,
                    0, 'queued', 0, 0, ?,
                    ?, ?, ?, ?
                )
                """,
                (
                    new_id,
                    row["job_type"],
                    row["codec"],
                    row["resolution"],
                    row["fps"],
                    row["quality"],
                    row["video_bitrate_kbps"],
                    row["audio_json"],
                    row["priority"],
                    row["max_attempts"],
                    row["require_hardware"],
                    row["allow_upscale"],
                    row["metadata_json"],
                    row["spec_json"],
                    row["output_kind"],
                    input_fields["input_kind"],
                    input_fields["input_upload_id"],
                    input_fields["input_path"],
                    input_fields["input_name"],
                    input_fields["input_size"],
                    input_fields["input_sha256"],
                    input_fields["input_mtime_ns"],
                    row["output_name"],
                    original["id"],
                    ts,
                    ts,
                    ts,
                    ts,
                ),
            )
            add_event(connection, new_id, "created", {"retry_of": original["id"]}, at=ts)
            return self._get_or_404(connection, new_id)

    # ------------------------------------------------------------------ query

    def list_jobs(
        self,
        *,
        states: list[str] | None = None,
        worker_id: str | None = None,
        limit: int = 100,
    ) -> list[sqlite3.Row]:
        clauses: list[str] = []
        params: list[Any] = []
        if states:
            placeholders = ",".join("?" for _ in states)
            clauses.append(f"state IN ({placeholders})")
            params.extend(states)
        if worker_id:
            clauses.append("worker_id = ?")
            params.append(worker_id)
        where = f"WHERE {' AND '.join(clauses)}" if clauses else ""
        limit = max(1, min(int(limit), 500))
        with self.db.read() as connection:
            return list(
                connection.execute(
                    f"SELECT * FROM jobs {where} ORDER BY created_at DESC LIMIT ?",
                    (*params, limit),
                ).fetchall()
            )

    # ------------------------------------------------------------------ worker flow

    def claim_next(self, worker_id: str) -> dict[str, Any] | None:
        ts = now()
        with self.db.transaction() as connection:
            worker = connection.execute(
                "SELECT * FROM workers WHERE id = ?", (worker_id,)
            ).fetchone()
            if worker is None:
                raise ApiError(401, "WORKER_UNAUTHORIZED", "worker no longer exists")
            if worker["protocol_version"] != self.settings.protocol_version:
                raise ApiError(426, "PROTOCOL_MISMATCH", "worker protocol version is not supported")
            active = connection.execute(
                "SELECT id FROM jobs WHERE worker_id = ? AND state IN ('claimed','processing','uploading')",
                (worker_id,),
            ).fetchone()
            if active is not None:
                raise ApiError(
                    409,
                    "WORKER_BUSY",
                    "worker already holds an active job",
                    details={"job_id": active["id"]},
                )
            if worker["availability"] == "paused":
                raise ApiError(409, "WORKER_PAUSED", "worker is paused and not accepting jobs")
            candidates = connection.execute(
                """
                SELECT * FROM jobs
                WHERE state = 'queued' AND available_at <= ?
                ORDER BY queue_released ASC, priority DESC, created_at ASC, id ASC
                LIMIT 100
                """,
                (ts,),
            ).fetchall()
            capabilities = json_loads(worker["capabilities_json"], {})
            preferred_codec = capabilities.get("preferred_codec") if isinstance(capabilities, dict) else None
            if preferred_codec:
                candidates = sorted(
                    candidates,
                    key=lambda item: (
                        int(item["queue_released"] or 0),
                        -int(item["priority"] or 0),
                        0 if str(item["codec"]) == str(preferred_codec) else 1,
                        float(item["created_at"] or 0),
                        str(item["id"]),
                    ),
                )
            row = None
            for candidate in candidates:
                if not _capabilities_can_run(capabilities, candidate):
                    continue
                ready, input_code, input_message = self._input_available(connection, candidate)
                if not ready:
                    self._mark_failed(
                        connection,
                        candidate,
                        input_code or "INPUT_GONE",
                        input_message or "input is not available",
                        ts,
                    )
                    continue
                row = candidate
                break
            if row is None:
                return None
            lease_token = new_secret(24)
            lease_expires_at = ts + self.settings.lease_seconds
            connection.execute(
                """
                UPDATE jobs SET
                    state = 'claimed', worker_id = ?, lease_token_hash = ?, lease_expires_at = ?,
                    stage = 'claimed', stage_progress = 0, progress = 0, queue_released = 0,
                    updated_at = ?
                WHERE id = ? AND state = 'queued'
                """,
                (worker_id, hash_secret(lease_token), lease_expires_at, ts, row["id"]),
            )
            connection.execute(
                "UPDATE workers SET current_job_id = ?, availability = 'busy', status = 'busy', "
                "last_seen_at = ?, updated_at = ? WHERE id = ?",
                (row["id"], ts, ts, worker_id),
            )
            add_event(connection, str(row["id"]), "claimed", {"worker_id": worker_id}, at=ts)
            job = self._get_or_404(connection, str(row["id"]))
        payload = job_to_worker_payload(job, lease_token)
        return payload

    def input_for_worker(self, job_id: str, worker_id: str, lease_token: str | None) -> tuple[sqlite3.Row, str]:
        with self.db.transaction() as connection:
            row = self._require_lease(
                connection, job_id, worker_id, lease_token, ("claimed", "processing", "uploading")
            )
            if row["input_kind"] == "url":
                raise ApiError(
                    409,
                    "NO_INPUT",
                    "this job has a URL input; its parameters are in the job spec",
                )
            if row["input_kind"] == "upload":
                upload = self.uploads.get(connection, str(row["input_upload_id"]))
                if upload is None or upload["state"] != "complete":
                    raise ApiError(410, "INPUT_GONE", "input upload is no longer available")
                path = self.uploads.blob_path(str(upload["id"]))
            else:
                path = Path(str(row["input_path"]))
            if not path.is_file():
                raise ApiError(410, "INPUT_GONE", "input file is no longer present on the server")
            return row, str(path)

    def ack(self, job_id: str, worker_id: str, lease_token: str | None) -> dict[str, Any]:
        ts = now()
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["state"] == "processing" and row["worker_id"] == worker_id:
                checked = self._require_lease(connection, job_id, worker_id, lease_token, ("processing",))
                return {
                    "job": job_to_worker_payload(checked, lease_token or ""),
                    "cancel_requested": bool(checked["cancel_requested"]),
                    "lease_expires_at": iso(checked["lease_expires_at"]),
                }
            row = self._require_lease(connection, job_id, worker_id, lease_token, ("claimed",))
            connection.execute(
                "UPDATE jobs SET state = 'processing', attempts = attempts + 1, started_at = ?, "
                "stage = 'processing', stage_progress = 0, progress = 0, updated_at = ? WHERE id = ?",
                (ts, ts, job_id),
            )
            add_event(connection, job_id, "acknowledged", {"worker_id": worker_id}, at=ts)
            updated = self._get_or_404(connection, job_id)
            return {
                "job": job_to_worker_payload(updated, lease_token or ""),
                "cancel_requested": bool(updated["cancel_requested"]),
                "lease_expires_at": iso(updated["lease_expires_at"]),
            }

    def progress(
        self, job_id: str, worker_id: str, lease_token: str | None, req: ProgressRequest
    ) -> dict[str, Any]:
        ts = now()
        with self.db.transaction() as connection:
            row = self._require_lease(
                connection, job_id, worker_id, lease_token, ("processing", "uploading")
            )
            if req.served_url is not None and row["job_type"] != "serve":
                raise ApiError(
                    422, "INVALID_JOB", "served_url is only reported by serve jobs"
                )
            progress_value = min(1.0, max(0.0, float(req.progress)))
            new_state = "uploading" if req.stage == "uploading" else row["state"]
            serve_deadline = row["serve_deadline"]
            if row["job_type"] == "serve" and req.served_url is not None and serve_deadline is None:
                spec = json_loads(row["spec_json"], {})
                seconds = spec.get("serve_seconds", 600) if isinstance(spec, dict) else 600
                try:
                    serve_seconds = float(seconds)
                except (TypeError, ValueError):
                    serve_seconds = 600.0
                serve_deadline = ts + max(10.0, min(3600.0, serve_seconds))
            connection.execute(
                """
                UPDATE jobs SET
                    state = ?, progress = ?, stage = ?, stage_progress = ?,
                    encoded_seconds = COALESCE(?, encoded_seconds),
                    total_seconds = COALESCE(?, total_seconds),
                    speed = ?, eta_seconds = ?,
                    uploaded_bytes = COALESCE(?, uploaded_bytes),
                    output_bytes = COALESCE(?, output_bytes),
                    served_url = COALESCE(?, served_url),
                    serve_deadline = ?,
                    updated_at = ?
                WHERE id = ?
                """,
                (
                    new_state,
                    progress_value,
                    req.stage,
                    min(1.0, max(0.0, float(req.stage_progress))),
                    req.encoded_seconds,
                    req.total_seconds,
                    req.speed,
                    req.eta_seconds,
                    req.uploaded_bytes,
                    req.output_bytes,
                    req.served_url,
                    serve_deadline,
                    ts,
                    job_id,
                ),
            )
            if req.served_url is not None and req.served_url != row["served_url"]:
                add_event(connection, job_id, "served_url", {"url": req.served_url}, at=ts)
            if req.diagnostics is not None:
                add_event(connection, job_id, "diagnostics", req.diagnostics, at=ts)
            updated = self._get_or_404(connection, job_id)
            return {
                "job_id": job_id,
                "state": updated["state"],
                "cancel_requested": bool(updated["cancel_requested"]),
                "lease_expires_at": iso(updated["lease_expires_at"]),
                "serve_deadline": iso(updated["serve_deadline"]),
                "serve_stop_requested": bool(updated["serve_stop_requested"]),
            }

    def extend_serve(
        self, job_id: str, seconds: int, *, worker_id: str | None = None
    ) -> sqlite3.Row:
        ts = now()
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["job_type"] != "serve":
                raise ApiError(422, "INVALID_JOB", "only serve jobs can be extended")
            if worker_id is not None and row["worker_id"] not in (None, worker_id):
                raise ApiError(403, "FORBIDDEN", "workers can only extend their own serve jobs")
            if row["state"] in TERMINAL_STATES:
                raise ApiError(409, "JOB_FINISHED", "the serve job has already finished")
            if not row["served_url"]:
                raise ApiError(409, "NOT_SERVING", "the job has not reported a served URL yet")
            if row["state"] != "processing" or row["stage"] != "serving":
                raise ApiError(409, "NOT_SERVING", "the job is no longer serving")
            current = row["serve_deadline"]
            base = max(ts, float(current)) if current is not None else ts
            deadline = base + float(seconds)
            connection.execute(
                "UPDATE jobs SET serve_deadline = ?, updated_at = ? WHERE id = ?",
                (deadline, ts, job_id),
            )
            add_event(
                connection,
                job_id,
                "serve_extended",
                {"seconds": int(seconds), "serve_deadline": iso(deadline)},
                at=ts,
            )
            return self._get_or_404(connection, job_id)

    def stop_serve(self, job_id: str, *, worker_id: str | None = None) -> sqlite3.Row:
        ts = now()
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["job_type"] != "serve":
                raise ApiError(422, "INVALID_JOB", "only serve jobs can be stopped")
            if worker_id is not None and row["worker_id"] not in (None, worker_id):
                raise ApiError(403, "FORBIDDEN", "workers can only stop their own serve jobs")
            if row["state"] in TERMINAL_STATES:
                return row
            if not row["served_url"]:
                raise ApiError(409, "NOT_SERVING", "the job has not reported a served URL yet")
            if row["state"] != "processing" or row["stage"] != "serving":
                raise ApiError(409, "NOT_SERVING", "the job is no longer serving")
            if row["serve_stop_requested"]:
                return row
            connection.execute(
                "UPDATE jobs SET serve_stop_requested = 1, updated_at = ? WHERE id = ?",
                (ts, job_id),
            )
            add_event(connection, job_id, "serve_stop_requested", {}, at=ts)
            return self._get_or_404(connection, job_id)

    def _clear_outputs(self, connection: sqlite3.Connection, job_id: str) -> None:
        rows = connection.execute(
            "SELECT id FROM uploads WHERE job_id = ? AND kind = 'output'", (job_id,)
        ).fetchall()
        for item in rows:
            self.uploads.delete_upload(connection, str(item["id"]), remove_files=True)
        try:
            self.uploads.output_path(job_id).unlink(missing_ok=True)
        except OSError:
            pass

    def _mark_canceled(self, connection: sqlite3.Connection, row: sqlite3.Row, message: str, ts: float) -> sqlite3.Row:
        self._clear_outputs(connection, str(row["id"]))
        connection.execute(
            """
            UPDATE jobs SET state = 'canceled', stage = 'canceled', error_code = 'CANCELED',
                error_message = ?, completed_at = ?, lease_token_hash = NULL,
                lease_expires_at = NULL, worker_id = NULL, output_path = NULL,
                output_upload_id = NULL, updated_at = ?
            WHERE id = ?
            """,
            (message, ts, ts, row["id"]),
        )
        add_event(connection, str(row["id"]), "canceled", {"message": message}, at=ts)
        self._release_worker(connection, row["worker_id"], str(row["id"]), ts)
        return self._get_or_404(connection, str(row["id"]))

    def _requeue(
        self,
        connection: sqlite3.Connection,
        row: sqlite3.Row,
        ts: float,
        *,
        backoff: float,
        reason: str,
        payload: dict[str, Any] | None = None,
        defer: bool = False,
    ) -> sqlite3.Row:
        self._clear_outputs(connection, str(row["id"]))
        connection.execute(
            """
            UPDATE jobs SET state = 'queued', stage = 'queued', stage_progress = 0, progress = 0,
                encoded_seconds = NULL, speed = NULL, eta_seconds = NULL, uploaded_bytes = NULL,
                output_bytes = NULL, output_path = NULL, output_upload_id = NULL, output_size = NULL,
                output_sha256 = NULL, served_url = NULL, serve_deadline = NULL,
                serve_stop_requested = 0, worker_id = NULL, lease_token_hash = NULL,
                lease_expires_at = NULL, available_at = ?,
                queue_released = CASE WHEN ? THEN 1 ELSE queue_released END,
                updated_at = ?
            WHERE id = ?
            """,
            (ts + backoff, 1 if defer else 0, ts, row["id"]),
        )
        event = {"reason": reason}
        if payload:
            event.update(payload)
        add_event(connection, str(row["id"]), "requeued", event, at=ts)
        self._release_worker(connection, row["worker_id"], str(row["id"]), ts)
        return self._get_or_404(connection, str(row["id"]))

    def _mark_failed(
        self, connection: sqlite3.Connection, row: sqlite3.Row, code: str, message: str, ts: float
    ) -> sqlite3.Row:
        self._clear_outputs(connection, str(row["id"]))
        connection.execute(
            """
            UPDATE jobs SET state = 'failed', stage = 'failed', error_code = ?, error_message = ?,
                completed_at = ?, lease_token_hash = NULL, lease_expires_at = NULL,
                output_path = NULL, output_upload_id = NULL, updated_at = ?
            WHERE id = ?
            """,
            (code, message, ts, ts, row["id"]),
        )
        add_event(connection, str(row["id"]), "failed", {"code": code, "message": message}, at=ts)
        self._release_worker(connection, row["worker_id"], str(row["id"]), ts)
        return self._get_or_404(connection, str(row["id"]))

    def fail(self, job_id: str, worker_id: str, lease_token: str | None, req: FailRequest) -> sqlite3.Row:
        ts = now()
        code = validate_error_code(req.code)
        message = req.message.strip()[:1200] or "worker reported a failure"
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["state"] in TERMINAL_STATES:
                if row["worker_id"] != worker_id and row["state"] == "canceled":
                    raise ApiError(410, "LEASE_LOST", "job is no longer leased to this worker")
                return row
            row = self._require_lease(connection, job_id, worker_id, lease_token, ACTIVE_STATES)
            if row["cancel_requested"] or code == "CANCELED":
                return self._mark_canceled(connection, row, "canceled: " + message, ts)
            if req.retryable and int(row["attempts"]) < int(row["max_attempts"]):
                return self._requeue(
                    connection,
                    row,
                    ts,
                    backoff=_retry_backoff(int(row["attempts"])),
                    reason="worker_retryable_failure",
                    payload={"code": code, "message": message},
                )
            return self._mark_failed(connection, row, code, message, ts)

    def release(self, job_id: str, worker_id: str, lease_token: str | None, req: ReleaseRequest) -> sqlite3.Row:
        ts = now()
        with self.db.transaction() as connection:
            row = self._require_lease(connection, job_id, worker_id, lease_token, ACTIVE_STATES)
            if row["cancel_requested"]:
                return self._mark_canceled(connection, row, "canceled before worker could continue", ts)
            return self._requeue(
                connection,
                row,
                ts,
                backoff=0.0,
                reason=req.reason.strip()[:120] or "released",
                payload={"voluntary": True},
                defer=True,
            )

    # ------------------------------------------------------------------ output upload

    def _upload_for_worker(
        self, connection: sqlite3.Connection, job_id: str, upload_id: str, worker_id: str
    ) -> sqlite3.Row:
        upload = self.uploads.get(connection, upload_id)
        if (
            upload is None
            or upload["kind"] != "output"
            or upload["job_id"] != job_id
            or upload["worker_id"] != worker_id
        ):
            raise ApiError(404, "UPLOAD_NOT_FOUND", "output upload does not exist for this job")
        return upload

    def init_output_upload(
        self, job_id: str, worker_id: str, lease_token: str | None, req: OutputUploadInitRequest
    ) -> dict[str, Any]:
        ts = now()
        expected_size = int(req.size_bytes)
        if expected_size > self.settings.max_output_bytes:
            raise ApiError(413, "OUTPUT_TOO_LARGE", "output is larger than max_output_bytes")
        expected_sha = validate_hex_sha256(req.sha256)
        filename = sanitize_filename(req.filename, fallback="output")
        with self.db.transaction() as connection:
            job = self._require_lease(connection, job_id, worker_id, lease_token, ("processing", "uploading"))
            existing = self.uploads.list_for_job(connection, job_id, kind="output")
            if req.restart:
                for item in existing:
                    self.uploads.delete_upload(connection, str(item["id"]), remove_files=True)
                try:
                    self.uploads.output_path(job_id).unlink(missing_ok=True)
                except OSError:
                    pass
                existing = []
            else:
                for item in existing:
                    if item["state"] == "complete":
                        return {
                            "upload": self.uploads.output_upload_status(connection, item),
                            "resumed": True,
                        }
                    if (
                        item["state"] == "uploading"
                        and int(item["expected_size"]) == expected_size
                        and (item["expected_sha256"] or expected_sha) == expected_sha
                    ):
                        return {
                            "upload": self.uploads.output_upload_status(connection, item),
                            "resumed": True,
                        }
                    self.uploads.delete_upload(connection, str(item["id"]), remove_files=True)
            filename = str(job["output_name"])
            upload = self.uploads.create(
                connection,
                kind="output",
                filename=filename,
                expected_size=expected_size,
                expected_sha256=expected_sha,
                job_id=job_id,
                worker_id=worker_id,
            )
            connection.execute(
                "UPDATE jobs SET state = 'uploading', stage = 'uploading', stage_progress = 0, "
                "output_bytes = ?, updated_at = ? WHERE id = ?",
                (expected_size, ts, job_id),
            )
            add_event(connection, job_id, "upload_started", {"upload_id": upload["id"], "size": expected_size}, at=ts)
            return {
                "upload": self.uploads.output_upload_status(connection, upload),
                "resumed": False,
            }

    def get_output_upload(self, job_id: str, upload_id: str, worker_id: str) -> dict[str, Any]:
        with self.db.read() as connection:
            upload = self._upload_for_worker(connection, job_id, upload_id, worker_id)
            return {"upload": self.uploads.output_upload_status(connection, upload)}

    def put_output_chunk(
        self,
        job_id: str,
        upload_id: str,
        index: int,
        data: bytes,
        worker_id: str,
        lease_token: str | None,
    ) -> dict[str, Any]:
        with self.db.transaction() as connection:
            self._require_lease(connection, job_id, worker_id, lease_token, ("processing", "uploading"))
            upload = self._upload_for_worker(connection, job_id, upload_id, worker_id)
            if upload["state"] != "uploading":
                raise ApiError(409, "UPLOAD_COMPLETE", "this output upload is already finalised")
            self._write_chunk(connection, upload, index, data)
            upload = self._upload_for_worker(connection, job_id, upload_id, worker_id)
            return {"upload": self.uploads.output_upload_status(connection, upload)}

    def _write_chunk(self, connection: sqlite3.Connection, upload: sqlite3.Row, index: int, data: bytes) -> None:
        from ..storage.files import chunk_count_for, chunk_size_for

        chunk_count = int(upload["chunk_count"])
        if index < 0 or index >= chunk_count:
            raise ApiError(416, "INVALID_CHUNK", "chunk index is outside this upload")
        expected = chunk_size_for(int(upload["expected_size"]), int(upload["chunk_size"]), index)
        if len(data) != expected:
            raise ApiError(
                400,
                "CHUNK_SIZE_MISMATCH",
                f"chunk {index} must be exactly {expected} bytes, got {len(data)}",
            )
        if chunk_count_for(int(upload["expected_size"]), int(upload["chunk_size"])) != chunk_count:
            raise ApiError(416, "INVALID_CHUNK", "upload chunk layout is inconsistent")
        self.uploads.write_chunk(connection, upload, index, data)

    def _finalize_output(
        self, connection: sqlite3.Connection, upload: sqlite3.Row
    ) -> tuple[sqlite3.Row, ApiError | None]:
        """Verify an output upload inside the caller's transaction.

        Returns ``(upload, error)``. When verification fails the upload row is
        marked failed and its temporary bytes are removed, but the error is
        returned rather than raised so the caller can commit that failed state
        before surfacing the error to the worker. Raising inside the ``with``
        transaction would roll the failed state back and leave a corrupt upload
        looking resumable.
        """

        if upload["state"] == "complete":
            return upload, None
        if upload["state"] != "uploading":
            return upload, ApiError(409, "UPLOAD_FAILED", "upload is not in a resumable state")
        upload_id = str(upload["id"])
        job_id = str(upload["job_id"])
        if not self.uploads.all_chunks_received(connection, upload):
            status = self.uploads.status_payload(connection, upload)
            return upload, ApiError(
                409,
                "UPLOAD_INCOMPLETE",
                "not all chunks have been received",
                details={"missing_ranges": status["missing_ranges"]},
            )
        part_path = self.uploads.part_path(upload_id)
        expected_size = int(upload["expected_size"])
        if not part_path.is_file() or part_path.stat().st_size != expected_size:
            self.uploads.update_state(connection, upload_id, "failed")
            self.uploads.remove_part(upload_id)
            add_event(
                connection,
                job_id,
                "output_invalid",
                {"reason": "incomplete_on_disk"},
                at=now(),
            )
            return upload, ApiError(409, "UPLOAD_INCOMPLETE", "upload data is incomplete on disk")
        actual_sha = compute_sha256(part_path)
        expected_sha = upload["expected_sha256"]
        if expected_sha and not safe_equal(actual_sha, str(expected_sha)):
            self.uploads.update_state(connection, upload_id, "failed", actual_sha256=actual_sha)
            self.uploads.remove_part(upload_id)
            add_event(
                connection,
                job_id,
                "output_invalid",
                {"reason": "checksum_mismatch", "expected": expected_sha, "actual": actual_sha},
                at=now(),
            )
            return upload, ApiError(
                422,
                "CHECKSUM_MISMATCH",
                "uploaded bytes do not match the declared SHA-256",
                details={"expected": expected_sha, "actual": actual_sha},
            )
        output_kind = str(self._get_or_404(connection, job_id)["output_kind"] or "mp4")
        try:
            validate_output_file(part_path, output_kind)
        except MediaValidationError as exc:
            self.uploads.update_state(connection, upload_id, "failed", actual_sha256=actual_sha)
            self.uploads.remove_part(upload_id)
            add_event(
                connection,
                job_id,
                "output_invalid",
                {"reason": exc.code, "message": exc.message, "output_kind": output_kind},
                at=now(),
            )
            return upload, ApiError(
                422,
                exc.code,
                f"output failed {output_kind.upper()} validation: {exc.message}",
            )
        final_path = self.uploads.output_path(job_id)
        final_path.parent.mkdir(parents=True, exist_ok=True)
        with self.uploads.locks.lock_for(upload_id):
            os.replace(part_path, final_path)
        self.uploads.update_state(connection, upload_id, "complete", actual_sha256=actual_sha, completed=True)
        add_event(
            connection,
            job_id,
            "output_verified",
            {"upload_id": upload_id, "size": expected_size, "sha256": actual_sha},
        )
        return self.uploads.get(connection, upload_id), None

    def finalize_output_upload(self, job_id: str, upload_id: str, worker_id: str, lease_token: str | None) -> dict[str, Any]:
        error: ApiError | None = None
        result: dict[str, Any] | None = None
        with self.db.transaction() as connection:
            self._require_lease(connection, job_id, worker_id, lease_token, ("processing", "uploading"))
            upload = self._upload_for_worker(connection, job_id, upload_id, worker_id)
            upload, error = self._finalize_output(connection, upload)
            if error is None:
                result = {"upload": self.uploads.output_upload_status(connection, upload)}
        if error is not None:
            raise error
        assert result is not None
        return result

    def complete(self, job_id: str, worker_id: str, lease_token: str | None, req: CompleteRequest) -> sqlite3.Row:
        ts = now()
        error: ApiError | None = None
        result: sqlite3.Row | None = None
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["state"] == "completed":
                if row["worker_id"] not in (None, worker_id):
                    raise ApiError(410, "LEASE_LOST", "job was completed by another worker")
                return row
            row = self._require_lease(connection, job_id, worker_id, lease_token, ("processing", "uploading"))
            if row["job_type"] == "serve" and not row["served_url"]:
                raise ApiError(
                    422,
                    "SERVED_URL_REQUIRED",
                    "a serve job must report served_url before it can complete",
                )
            upload_id = req.output_upload_id or row["output_upload_id"]
            if not upload_id:
                raise ApiError(422, "OUTPUT_REQUIRED", "output_upload_id is required to complete a job")
            upload = self._upload_for_worker(connection, job_id, str(upload_id), worker_id)
            if upload["state"] != "complete":
                upload, error = self._finalize_output(connection, upload)
            if error is None:
                assert upload is not None
                output_path = self.uploads.output_path(job_id)
                if not output_path.is_file():
                    error = ApiError(410, "OUTPUT_GONE", "verified output file is missing from storage")
                else:
                    connection.execute(
                        """
                        UPDATE jobs SET state = 'completed', progress = 1, stage = 'completed',
                            stage_progress = 1, output_upload_id = ?, output_path = ?, output_size = ?,
                            output_sha256 = ?, completed_at = ?, updated_at = ?,
                            lease_token_hash = NULL, lease_expires_at = NULL, error_code = NULL,
                            error_message = NULL
                        WHERE id = ?
                        """,
                        (
                            upload["id"],
                            str(output_path),
                            int(upload["expected_size"]),
                            upload["actual_sha256"],
                            ts,
                            ts,
                            job_id,
                        ),
                    )
                    add_event(
                        connection,
                        job_id,
                        "completed",
                        {"worker_id": worker_id, "size": int(upload["expected_size"])},
                        at=ts,
                    )
                    # output_path marks the artifact as available; worker_id stays for history.
                    self._release_worker(connection, worker_id, job_id, ts)
                    result = self._get_or_404(connection, job_id)
        if error is not None:
            raise error
        assert result is not None
        return result

    # ------------------------------------------------------------------ input upload finalize

    def finalize_input_upload(self, upload_id: str) -> sqlite3.Row:
        error: ApiError | None = None
        result: sqlite3.Row | None = None
        with self.db.transaction() as connection:
            upload = self.uploads.get(connection, upload_id)
            if upload is None or upload["kind"] != "input":
                raise ApiError(404, "UPLOAD_NOT_FOUND", "input upload does not exist")
            if upload["state"] == "complete":
                return upload
            if upload["state"] != "uploading":
                raise ApiError(409, "UPLOAD_FAILED", "input upload has failed; start a new one")
            if not self.uploads.all_chunks_received(connection, upload):
                status = self.uploads.status_payload(connection, upload)
                raise ApiError(
                    409,
                    "UPLOAD_INCOMPLETE",
                    "not all chunks have been received",
                    details={"missing_ranges": status["missing_ranges"]},
                )
            part_path = self.uploads.part_path(upload_id)
            expected_size = int(upload["expected_size"])
            if not part_path.is_file() or part_path.stat().st_size != expected_size:
                raise ApiError(409, "UPLOAD_INCOMPLETE", "upload data is incomplete on disk")
            actual_sha = compute_sha256(part_path)
            expected_sha = upload["expected_sha256"]
            if expected_sha and not safe_equal(actual_sha, str(expected_sha)):
                self.uploads.update_state(connection, upload_id, "failed", actual_sha256=actual_sha)
                self.uploads.remove_part(upload_id)
                error = ApiError(
                    422,
                    "CHECKSUM_MISMATCH",
                    "uploaded bytes do not match the declared SHA-256",
                    details={"expected": expected_sha, "actual": actual_sha},
                )
            else:
                is_zip = str(upload["filename"]).lower().endswith(".zip")
                try:
                    if is_zip:
                        validate_zip_file(part_path)
                    else:
                        validate_mp4_file(part_path)
                except MediaValidationError as exc:
                    self.uploads.update_state(connection, upload_id, "failed", actual_sha256=actual_sha)
                    self.uploads.remove_part(upload_id)
                    error = ApiError(
                        422, exc.code, f"input failed ZIP validation: {exc.message}"
                    )
                except MP4ValidationError as exc:
                    self.uploads.update_state(connection, upload_id, "failed", actual_sha256=actual_sha)
                    self.uploads.remove_part(upload_id)
                    error = ApiError(422, exc.code, f"input failed MP4 validation: {exc.message}")
                else:
                    blob_path = self.uploads.blob_path(upload_id)
                    blob_path.parent.mkdir(parents=True, exist_ok=True)
                    with self.uploads.locks.lock_for(upload_id):
                        os.replace(part_path, blob_path)
                    self.uploads.update_state(
                        connection, upload_id, "complete", actual_sha256=actual_sha, completed=True
                    )
                    result = self.uploads.get(connection, upload_id)
        if error is not None:
            raise error
        assert result is not None
        return result

    # ------------------------------------------------------------------ cancel / delete

    def cancel(self, job_id: str, *, worker_id: str | None = None) -> sqlite3.Row:
        ts = now()
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if worker_id is not None and row["worker_id"] not in (None, worker_id):
                raise ApiError(403, "FORBIDDEN", "workers can only cancel their own jobs")
            if row["state"] in TERMINAL_STATES:
                return row
            if row["state"] == "queued":
                return self._mark_canceled(connection, row, "canceled before processing started", ts)
            if worker_id is not None:
                # A worker cancelling its own job is already in a position to
                # stop local work, so the cancellation is immediate. Client
                # cancellation of a running job stays cooperative via
                # cancel_requested so the iPhone can finish its current write
                # and report the real outcome.
                return self._mark_canceled(connection, row, "canceled by worker", ts)
            connection.execute(
                "UPDATE jobs SET cancel_requested = 1, updated_at = ? WHERE id = ?", (ts, job_id)
            )
            add_event(connection, job_id, "cancel_requested", {"worker_id": worker_id}, at=ts)
            return self._get_or_404(connection, job_id)

    def delete(self, job_id: str) -> None:
        with self.db.transaction() as connection:
            row = self._get_or_404(connection, job_id)
            if row["state"] in ACTIVE_STATES:
                raise ApiError(409, "JOB_ACTIVE", "cancel the job and wait for it to stop before deleting it")
            self._clear_outputs(connection, job_id)
            connection.execute("DELETE FROM job_events WHERE job_id = ?", (job_id,))
            connection.execute("DELETE FROM jobs WHERE id = ?", (job_id,))

    # ------------------------------------------------------------------ heartbeat

    def heartbeat_lease(
        self,
        worker_id: str,
        job_id: str | None,
        lease_token: str | None,
        availability: str | None = None,
    ) -> dict[str, Any]:
        ts = now()
        with self.db.transaction() as connection:
            if not job_id:
                active = connection.execute(
                    "SELECT id FROM jobs WHERE worker_id = ? AND state IN ('claimed','processing','uploading')",
                    (worker_id,),
                ).fetchone()
                if active is None:
                    new_availability = availability or "idle"
                    connection.execute(
                        "UPDATE workers SET current_job_id = NULL, availability = ?, status = ?, updated_at = ? WHERE id = ?",
                        (new_availability, new_availability, ts, worker_id),
                    )
                return {"lease_valid": None, "cancel_requested": False, "lease_expires_at": None, "state": None}
            row = connection.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
            if row is None:
                return {"lease_valid": False, "cancel_requested": False, "lease_expires_at": None, "state": None}
            if row["state"] in TERMINAL_STATES:
                # Job already finished (e.g. completed by an earlier request whose
                # response was lost on the wire): tell the worker the final state.
                new_availability = availability or "idle"
                connection.execute(
                    "UPDATE workers SET current_job_id = NULL, availability = ?, status = ?, updated_at = ? "
                    "WHERE id = ? AND (current_job_id = ? OR current_job_id IS NULL)",
                    (new_availability, new_availability, ts, worker_id, job_id),
                )
                return {
                    "lease_valid": row["state"] == "completed" and row["worker_id"] == worker_id,
                    "job_finished": True,
                    "cancel_requested": False,
                    "lease_expires_at": None,
                    "state": row["state"],
                }
            token_ok = bool(lease_token) and safe_equal(
                hash_secret(lease_token or ""), row["lease_token_hash"] or "x"
            )
            if row["worker_id"] != worker_id or not token_ok:
                # Stale attempt: it no longer owns the job. Clean up worker state if it still points here.
                new_availability = availability or "idle"
                connection.execute(
                    "UPDATE workers SET current_job_id = NULL, availability = ?, status = ?, updated_at = ? "
                    "WHERE id = ? AND (current_job_id = ? OR current_job_id IS NULL)",
                    (new_availability, new_availability, ts, worker_id, job_id),
                )
                return {
                    "lease_valid": False,
                    "cancel_requested": False,
                    "lease_expires_at": None,
                    "state": row["state"],
                }
            new_expiry = ts + self.settings.lease_seconds
            connection.execute(
                "UPDATE jobs SET lease_expires_at = ?, updated_at = ? WHERE id = ?",
                (new_expiry, ts, job_id),
            )
            connection.execute(
                "UPDATE workers SET current_job_id = ?, availability = 'busy', status = 'busy', updated_at = ? WHERE id = ?",
                (job_id, ts, worker_id),
            )
            return {
                "lease_valid": True,
                "cancel_requested": bool(row["cancel_requested"]),
                "lease_expires_at": iso(new_expiry),
                "state": row["state"],
            }

    # ------------------------------------------------------------------ sweeper

    def sweep(self, *, now_ts: float | None = None) -> dict[str, int]:
        ts = now_ts if now_ts is not None else now()
        counts = {"leases": 0, "canceled": 0, "requeued": 0, "failed": 0, "uploads": 0, "outputs": 0}
        with self.db.transaction() as connection:
            expired = connection.execute(
                "SELECT * FROM jobs WHERE state IN ('claimed','processing','uploading') AND lease_expires_at <= ?",
                (ts,),
            ).fetchall()
            for row in expired:
                counts["leases"] += 1
                if row["cancel_requested"]:
                    self._mark_canceled(connection, row, "canceled after worker lease expired", ts)
                    counts["canceled"] += 1
                    continue
                if row["state"] == "claimed":
                    self._requeue(connection, row, ts, backoff=0.0, reason="lease_expired_before_ack")
                    counts["requeued"] += 1
                    continue
                if int(row["attempts"]) < int(row["max_attempts"]):
                    self._requeue(
                        connection,
                        row,
                        ts,
                        backoff=0.0,
                        reason="lease_expired",
                    )
                    counts["requeued"] += 1
                else:
                    self._mark_failed(
                        connection,
                        row,
                        "WORKER_LOST",
                        f"worker stopped responding and the job exhausted {row['max_attempts']} attempt(s)",
                        ts,
                    )
                    counts["failed"] += 1

            stale_cutoff = ts - self.settings.upload_stale_seconds
            uploads = connection.execute(
                "SELECT * FROM uploads WHERE state = 'uploading' AND updated_at < ?", (stale_cutoff,)
            ).fetchall()
            for upload in uploads:
                self.uploads.delete_upload(connection, str(upload["id"]), remove_files=True)
                counts["uploads"] += 1

            if self.settings.output_retention_seconds > 0:
                cutoff = ts - self.settings.output_retention_seconds
                outputs = connection.execute(
                    "SELECT id, output_path FROM jobs WHERE state = 'completed' AND output_path IS NOT NULL AND completed_at < ?",
                    (cutoff,),
                ).fetchall()
                for row in outputs:
                    try:
                        Path(str(row["output_path"])).unlink(missing_ok=True)
                    except OSError:
                        pass
                    connection.execute(
                        "UPDATE jobs SET output_path = NULL, output_upload_id = NULL, updated_at = ? WHERE id = ?",
                        (ts, row["id"]),
                    )
                    upload_rows = connection.execute(
                        "SELECT id FROM uploads WHERE job_id = ? AND kind = 'output'", (row["id"],)
                    ).fetchall()
                    for upload in upload_rows:
                        self.uploads.delete_upload(connection, str(upload["id"]), remove_files=True)
                    add_event(connection, str(row["id"]), "output_expired", {}, at=ts)
                    counts["outputs"] += 1
        return counts
