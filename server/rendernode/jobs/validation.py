"""Server-side job specification validation.

The iPhone validates every job again against the real media file and the
runtime encoder list. This module only rejects specifications that are
contradictory before they ever reach the queue.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from ..errors import ApiError
from ..schemas import AudioSettings, JobCreateRequest
from .resolution import parse_resolution

QUALITY_PRESETS = ("low", "medium", "high")
JOB_TYPES = ("transcode", "h264", "hevc", "resize", "bitrate", "mux", "compress")


@dataclass(frozen=True)
class NormalizedSpec:
    job_type: str
    codec: str
    resolution: str
    fps: float | None
    quality: str | None
    video_bitrate_kbps: int | None
    audio: dict[str, Any]
    priority: int
    require_hardware: bool
    allow_upscale: bool
    metadata: dict[str, Any]
    max_attempts: int
    output_name: str | None


def normalize_audio(audio: AudioSettings | None) -> dict[str, Any]:
    if audio is None:
        audio = AudioSettings()
    if audio.mode == "aac":
        return {
            "mode": "aac",
            "bitrate_kbps": int(audio.bitrate_kbps or 192),
            "channels": int(audio.channels or 2),
        }
    return {"mode": audio.mode, "bitrate_kbps": None, "channels": None}


def normalize_job_request(req: JobCreateRequest) -> NormalizedSpec:
    codec = req.codec
    job_type = req.job_type

    if job_type == "h264" and codec != "h264":
        raise ApiError(422, "CODEC_MISMATCH", "job_type 'h264' requires codec 'h264'")
    if job_type == "hevc" and codec != "hevc":
        raise ApiError(422, "CODEC_MISMATCH", "job_type 'hevc' requires codec 'hevc'")

    resolution = parse_resolution(req.resolution).raw

    fps: float | None
    if req.fps in (None, "source"):
        fps = None
    elif isinstance(req.fps, int):
        fps = float(req.fps)
    else:
        raise ApiError(422, "VALIDATION_ERROR", "fps must be 'source' or an integer")

    quality = req.quality
    bitrate = req.video_bitrate_kbps

    if codec == "copy":
        if resolution != "source":
            raise ApiError(
                422, "INVALID_JOB", "codec 'copy' requires resolution 'source'"
            )
        if fps is not None:
            raise ApiError(422, "INVALID_JOB", "codec 'copy' requires fps 'source'")
        if quality is not None or bitrate is not None:
            raise ApiError(
                422,
                "INVALID_JOB",
                "codec 'copy' cannot be combined with quality or video_bitrate_kbps",
            )
        if req.require_hardware:
            raise ApiError(
                422, "INVALID_JOB", "codec 'copy' cannot require hardware encoding"
            )
        if job_type == "bitrate":
            raise ApiError(422, "INVALID_JOB", "a bitrate job needs a video encoder")
    else:
        if quality is None and bitrate is None:
            quality = "medium"

    if job_type == "resize" and resolution == "source":
        raise ApiError(422, "INVALID_JOB", "a resize job needs a target resolution")
    if job_type == "bitrate" and bitrate is None and quality is None:
        raise ApiError(422, "INVALID_JOB", "a bitrate job needs a bitrate or quality")

    return NormalizedSpec(
        job_type=job_type,
        codec=codec,
        resolution=resolution,
        fps=fps,
        quality=quality,
        video_bitrate_kbps=bitrate,
        audio=normalize_audio(req.audio),
        priority=int(req.priority),
        require_hardware=bool(req.require_hardware),
        allow_upscale=bool(req.allow_upscale),
        metadata=dict(req.metadata),
        max_attempts=int(req.max_attempts),
        output_name=req.output_name,
    )
