"""JSON shapes shared by the API, the worker protocol and the Python SDK."""

from __future__ import annotations

import sqlite3
from datetime import datetime, timezone
from typing import Any

from .db import json_loads

RESOLUTION_LABELS = ("source", "480p", "720p", "1080p", "1440p", "2160p")


def iso(ts: float | None) -> str | None:
    if ts is None:
        return None
    return (
        datetime.fromtimestamp(float(ts), tz=timezone.utc)
        .isoformat(timespec="milliseconds")
        .replace("+00:00", "Z")
    )


def decode_fps(value: float | None) -> int | str | None:
    if value is None:
        return "source"
    rounded = float(value)
    if abs(rounded - round(rounded)) < 1e-6:
        return int(round(rounded))
    return rounded


def audio_from_row(row: sqlite3.Row | dict[str, Any]) -> dict[str, Any]:
    audio = json_loads(row["audio_json"], {})
    if not isinstance(audio, dict):
        audio = {}
    return {
        "mode": audio.get("mode", "aac"),
        "bitrate_kbps": audio.get("bitrate_kbps"),
        "channels": audio.get("channels"),
    }


def job_to_dict(
    row: sqlite3.Row | dict[str, Any],
    *,
    queue_reason: str | None = None,
    waiting_for_capability: str | None = None,
) -> dict[str, Any]:
    """Public job view. Never exposes server paths or lease secrets."""

    output_available = bool(row["output_path"]) and row["state"] == "completed"
    payload: dict[str, Any] = {
        "id": row["id"],
        "state": row["state"],
        "job_type": row["job_type"],
        "codec": row["codec"],
        "resolution": row["resolution"],
        "fps": decode_fps(row["fps"]),
        "quality": row["quality"],
        "video_bitrate_kbps": row["video_bitrate_kbps"],
        "audio": audio_from_row(row),
        "priority": row["priority"],
        "metadata": json_loads(row["metadata_json"], {}),
        "require_hardware": bool(row["require_hardware"]),
        "allow_upscale": bool(row["allow_upscale"]),
        "spec": json_loads(row["spec_json"], {}),
        "output_kind": row["output_kind"],
        "served_url": row["served_url"],
        "serve_deadline": iso(row["serve_deadline"]),
        "serve_stop_requested": bool(row["serve_stop_requested"]),
        "queue_reason": queue_reason,
        "waiting_for_capability": waiting_for_capability,
        "attempts": row["attempts"],
        "max_attempts": row["max_attempts"],
        "worker_id": row["worker_id"],
        "input": {
            "name": row["input_name"],
            "size_bytes": row["input_size"],
            "sha256": row["input_sha256"],
            "upload_id": row["input_upload_id"],
        },
        "output": {
            "name": row["output_name"],
            "size_bytes": row["output_size"],
            "sha256": row["output_sha256"],
            "available": output_available,
            "url": f"/api/jobs/{row['id']}/output" if output_available else None,
        },
        "progress": float(row["progress"] or 0.0),
        "stage": row["stage"],
        "stage_progress": float(row["stage_progress"] or 0.0),
        "encoded_seconds": row["encoded_seconds"],
        "total_seconds": row["total_seconds"],
        "speed": row["speed"],
        "eta_seconds": row["eta_seconds"],
        "uploaded_bytes": row["uploaded_bytes"],
        "output_bytes": row["output_bytes"],
        "error_code": row["error_code"],
        "error_message": row["error_message"],
        "error": (
            {"code": row["error_code"], "message": row["error_message"]}
            if row["error_code"]
            else None
        ),
        "cancel_requested": bool(row["cancel_requested"]),
        "retry_of": row["retry_of"],
        "created_at": iso(row["created_at"]),
        "queued_at": iso(row["queued_at"]),
        "started_at": iso(row["started_at"]),
        "completed_at": iso(row["completed_at"]),
        "updated_at": iso(row["updated_at"]),
    }
    return payload


def job_to_worker_payload(row: sqlite3.Row | dict[str, Any], lease_token: str) -> dict[str, Any]:
    """Everything the iPhone needs to validate and run one leased job."""

    return {
        "id": row["id"],
        "state": row["state"],
        "job_type": row["job_type"],
        "codec": row["codec"],
        "resolution": row["resolution"],
        "fps": decode_fps(row["fps"]),
        "quality": row["quality"],
        "video_bitrate_kbps": row["video_bitrate_kbps"],
        "audio": audio_from_row(row),
        "priority": row["priority"],
        "metadata": json_loads(row["metadata_json"], {}),
        "require_hardware": bool(row["require_hardware"]),
        "allow_upscale": bool(row["allow_upscale"]),
        "spec": json_loads(row["spec_json"], {}),
        "output_kind": row["output_kind"],
        "input": {
            "name": row["input_name"],
            "size_bytes": row["input_size"],
            "sha256": row["input_sha256"],
            "url": f"/api/jobs/{row['id']}/input",
        },
        "output": {"name": row["output_name"], "container": row["output_kind"]},
        "lease_token": lease_token,
        "lease_expires_at": iso(row["lease_expires_at"]),
        "cancel_requested": bool(row["cancel_requested"]),
    }


def worker_to_dict(
    row: sqlite3.Row | dict[str, Any],
    *,
    now_ts: float,
    offline_after_seconds: float,
) -> dict[str, Any]:
    online = (now_ts - float(row["last_seen_at"])) <= offline_after_seconds
    availability = row["availability"] if online else "offline"
    return {
        "id": row["id"],
        "name": row["name"],
        "model": row["model"],
        "os_version": row["os_version"],
        "app_version": row["app_version"],
        "protocol_version": row["protocol_version"],
        "online": online,
        "availability": availability,
        "status": row["status"] if online else "offline",
        "current_job_id": row["current_job_id"] if online else None,
        "thermal_state": row["thermal_state"],
        "battery_level": row["battery_level"],
        "is_charging": None if row["is_charging"] is None else bool(row["is_charging"]),
        "low_power_mode": None if row["low_power_mode"] is None else bool(row["low_power_mode"]),
        "capabilities": json_loads(row["capabilities_json"], {}),
        "created_at": iso(row["created_at"]),
        "registered_at": iso(row["registered_at"]),
        "last_seen_at": iso(row["last_seen_at"]),
    }


def server_info(settings: Any, server_id: str) -> dict[str, Any]:
    return {
        "name": settings.server_name,
        "id": server_id,
        "version": settings.version,
        "protocol_version": settings.protocol_version,
        "lease_seconds": settings.lease_seconds,
        "heartbeat_interval_seconds": max(1.0, min(10.0, settings.lease_seconds / 3.0)),
        "chunk_size": settings.chunk_size,
        "max_output_bytes": settings.max_output_bytes,
        "output_retention_seconds": settings.output_retention_seconds,
    }
