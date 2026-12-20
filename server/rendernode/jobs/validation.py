"""Server-side job specification validation.

The iPhone validates every job again against the real media file, the runtime
encoder list and the live web page. This module only rejects specifications
that are contradictory before they ever reach the queue.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from ..errors import ApiError
from ..schemas import AudioSettings, JobCreateRequest, clean_url
from .resolution import parse_resolution

QUALITY_PRESETS = ("low", "medium", "high")
VIDEO_JOB_TYPES = ("transcode", "h264", "hevc", "resize", "bitrate", "mux", "compress")
WEB_JOB_TYPES = ("web_shot", "serve", "view")
JOB_TYPES = VIDEO_JOB_TYPES + WEB_JOB_TYPES

WEB_SHOT_KEYS = ("url", "width", "height", "scale", "wait_ms", "full_page", "format", "quality")
SERVE_KEYS = ("serve_seconds", "port", "index")
WEB_SHOT_MIN_DIMENSION = 64
WEB_SHOT_MAX_DIMENSION = 4096
WEB_SHOT_MAX_EDGE = 8192
WEB_SHOT_MAX_PIXELS = 64_000_000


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
    spec: dict[str, Any]
    output_kind: str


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


def _spec_error(message: str) -> ApiError:
    return ApiError(422, "VALIDATION_ERROR", message)


def _check_keys(spec: dict[str, Any], allowed: tuple[str, ...], job_type: str) -> None:
    unknown = sorted(key for key in spec if key not in allowed)
    if unknown:
        raise _spec_error(f"unknown {job_type} spec key(s): {', '.join(unknown)}")


def _int_in_range(value: Any, name: str, low: int, high: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise _spec_error(f"spec.{name} must be an integer")
    if not low <= value <= high:
        raise _spec_error(f"spec.{name} must be between {low} and {high}")
    return value


def _bool_value(value: Any, name: str) -> bool:
    if not isinstance(value, bool):
        raise _spec_error(f"spec.{name} must be a boolean")
    return value


def _cleaned_url(value: Any, name: str) -> str:
    if not isinstance(value, str):
        raise _spec_error(f"{name} must be a string")
    try:
        return clean_url(value)
    except ValueError as exc:
        raise _spec_error(str(exc)) from exc


def _relative_path(value: Any, name: str) -> str:
    if not isinstance(value, str):
        raise _spec_error(f"{name} must be a string")
    cleaned = value.strip()
    if not cleaned or len(cleaned) > 255:
        raise _spec_error(f"{name} must be a relative path of at most 255 characters")
    if any(ord(char) < 0x20 or ord(char) == 0x7F for char in cleaned):
        raise _spec_error(f"{name} contains control characters")
    if "\\" in cleaned or cleaned.startswith("/"):
        raise _spec_error(f"{name} must be relative and must not contain backslashes")
    if len(cleaned) >= 2 and cleaned[1] == ":":
        raise _spec_error(f"{name} must not have a drive prefix")
    for part in cleaned.split("/"):
        if part in ("", ".", ".."):
            raise _spec_error(f"{name} must not contain empty, '.' or '..' components")
    return cleaned


def _with_extension(name: str | None, extension: str, *alternatives: str) -> str | None:
    if name is None:
        return None
    lowered = name.lower()
    if lowered.endswith(extension) or any(lowered.endswith(item) for item in alternatives):
        return name
    return name + extension


def _normalize_web_shot(req: JobCreateRequest) -> tuple[dict[str, Any], str]:
    spec = dict(req.spec)
    _check_keys(spec, WEB_SHOT_KEYS, "web_shot")

    raw_url = req.url if req.url is not None else spec.get("url")
    if raw_url is None:
        raise _spec_error("a web_shot job needs a url in spec or the url field")
    url = _cleaned_url(raw_url, "spec.url")
    if req.url is not None and "url" in spec:
        if _cleaned_url(spec["url"], "spec.url") != url:
            raise _spec_error("the web_shot spec.url and url field must match")
    spec["url"] = url

    width = _int_in_range(
        spec.get("width", 1280), "width", WEB_SHOT_MIN_DIMENSION, WEB_SHOT_MAX_DIMENSION
    )
    height = _int_in_range(
        spec.get("height", 800), "height", WEB_SHOT_MIN_DIMENSION, WEB_SHOT_MAX_DIMENSION
    )
    scale_value = spec.get("scale", 1.0)
    if isinstance(scale_value, bool) or not isinstance(scale_value, (int, float)):
        raise _spec_error("spec.scale must be a number")
    scale = float(scale_value)
    if not 1.0 <= scale <= 3.0:
        raise _spec_error("spec.scale must be between 1 and 3")
    scaled_width = width * scale
    scaled_height = height * scale
    if scaled_width > WEB_SHOT_MAX_EDGE or scaled_height > WEB_SHOT_MAX_EDGE:
        raise _spec_error("scaled screenshot edges must be 8192 pixels or less")
    if scaled_width * scaled_height > WEB_SHOT_MAX_PIXELS:
        raise _spec_error("screenshot output must be 64 megapixels or less")
    wait_ms = _int_in_range(spec.get("wait_ms", 1500), "wait_ms", 0, 30000)
    full_page = _bool_value(spec.get("full_page", False), "full_page")
    image_format = spec.get("format", "png")
    if image_format not in ("png", "jpeg"):
        raise _spec_error("spec.format must be 'png' or 'jpeg'")
    quality: int | None = None
    if image_format == "jpeg":
        quality = _int_in_range(spec.get("quality", 85), "quality", 1, 100)
    elif "quality" in spec:
        raise _spec_error("spec.quality applies only to jpeg screenshots")

    normalized: dict[str, Any] = {
        "url": url,
        "width": width,
        "height": height,
        "scale": int(scale) if scale.is_integer() else scale,
        "wait_ms": wait_ms,
        "full_page": full_page,
        "format": image_format,
    }
    if quality is not None:
        normalized["quality"] = quality
    return normalized, ("jpeg" if image_format == "jpeg" else "png")


def _normalize_serve(req: JobCreateRequest) -> dict[str, Any]:
    spec = dict(req.spec)
    _check_keys(spec, SERVE_KEYS, "serve")

    seconds_value = spec.get("serve_seconds", 600)
    if isinstance(seconds_value, bool) or not isinstance(seconds_value, (int, float)):
        raise _spec_error("spec.serve_seconds must be a number")
    seconds = float(seconds_value)
    if not 10.0 <= seconds <= 3600.0:
        raise _spec_error("spec.serve_seconds must be between 10 and 3600")
    port = _int_in_range(spec.get("port", 0), "port", 0, 65535)
    if 0 < port < 1024:
        raise _spec_error("spec.port must be 0 or between 1024 and 65535")
    index = _relative_path(spec.get("index", "index.html"), "spec.index")
    return {
        "serve_seconds": int(seconds) if seconds.is_integer() else seconds,
        "port": port,
        "index": index,
    }


def _normalize_view(req: JobCreateRequest) -> dict[str, Any]:
    if req.spec:
        unknown = sorted(req.spec)
        raise _spec_error(f"unknown view spec key(s): {', '.join(unknown)}")
    if req.url is None:
        raise _spec_error("a view job needs a url")
    return {"url": _cleaned_url(req.url, "url")}


def _normalize_video(req: JobCreateRequest) -> NormalizedSpec:
    codec = req.codec
    job_type = req.job_type
    if codec == "none":
        raise ApiError(422, "INVALID_JOB", "video jobs cannot use codec 'none'")
    if req.spec:
        raise _spec_error("spec is only supported for web_shot and serve jobs")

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
        output_name=_with_extension(req.output_name, ".mp4"),
        spec={},
        output_kind="mp4",
    )


def _web_job(
    req: JobCreateRequest,
    *,
    spec: dict[str, Any],
    output_kind: str,
    output_name: str | None,
) -> NormalizedSpec:
    return NormalizedSpec(
        job_type=req.job_type,
        codec="none",
        resolution="source",
        fps=None,
        quality=None,
        video_bitrate_kbps=None,
        audio={"mode": "none", "bitrate_kbps": None, "channels": None},
        priority=int(req.priority),
        require_hardware=False,
        allow_upscale=False,
        metadata=dict(req.metadata),
        max_attempts=int(req.max_attempts),
        output_name=output_name,
        spec=spec,
        output_kind=output_kind,
    )


def normalize_job_request(req: JobCreateRequest) -> NormalizedSpec:
    job_type = req.job_type
    if job_type == "web_shot":
        spec, output_kind = _normalize_web_shot(req)
        if output_kind == "jpeg":
            output_name = _with_extension(req.output_name, ".jpg", ".jpeg")
        else:
            output_name = _with_extension(req.output_name, ".png")
        return _web_job(
            req, spec=spec, output_kind=output_kind, output_name=output_name
        )
    if job_type == "serve":
        return _web_job(
            req,
            spec=_normalize_serve(req),
            output_kind="json",
            output_name=_with_extension(req.output_name, ".json"),
        )
    if job_type == "view":
        return _web_job(
            req,
            spec=_normalize_view(req),
            output_kind="zip",
            output_name=_with_extension(req.output_name, ".zip"),
        )
    return _normalize_video(req)
