"""Server-side job specification validation.

The iPhone validates every job again against the real media file, the runtime
encoder list and the live web page. This module only rejects specifications
that are contradictory before they ever reach the queue.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any

from ..errors import ApiError
from ..schemas import AudioSettings, JobCreateRequest, clean_url
from .resolution import parse_resolution

QUALITY_PRESETS = ("low", "medium", "high")
VIDEO_JOB_TYPES = ("transcode", "h264", "hevc", "resize", "bitrate", "mux", "compress")
WEB_JOB_TYPES = ("web_shot", "serve", "view")
JOB_TYPES = VIDEO_JOB_TYPES + WEB_JOB_TYPES

WEB_SHOT_KEYS = (
    "url", "width", "height", "scale", "wait_ms", "full_page", "format", "quality",
    "actions", "headers", "cookies", "capture_console", "capture_network",
)
SERVE_KEYS = ("serve_seconds", "port", "index", "token")
WEB_SHOT_MIN_DIMENSION = 64
WEB_SHOT_MAX_DIMENSION = 4096
WEB_SHOT_MAX_EDGE = 8192
WEB_SHOT_MAX_PIXELS = 64_000_000
ACTION_TYPES = ("wait", "wait_for_selector", "click", "type", "scroll", "eval")
ACTION_KEYS = {
    "wait": {"type", "ms"},
    "wait_for_selector": {"type", "selector", "timeout_ms"},
    "click": {"type", "selector"},
    "type": {"type", "selector", "text"},
    "scroll": {"type", "x", "y"},
    "eval": {"type", "script"},
}
HEADER_NAME_RE = re.compile(r"^[A-Za-z0-9-]{1,64}$")
COOKIE_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
COOKIE_DOMAIN_RE = re.compile(r"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$")
SERVE_TOKEN_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
FORBIDDEN_HEADERS = {"host", "content-length", "connection", "cookie", "transfer-encoding"}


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


def _selector_value(value: Any, name: str) -> str:
    if not isinstance(value, str):
        raise _spec_error(f"{name} must be a string")
    cleaned = value.strip()
    if not cleaned or len(cleaned) > 1024 or "\x00" in cleaned:
        raise _spec_error(f"{name} must be 1 to 1024 characters without NUL bytes")
    return cleaned


def _normalize_actions(value: Any) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        raise _spec_error("spec.actions must be a list")
    if len(value) > 50:
        raise _spec_error("spec.actions can contain at most 50 steps")
    normalized: list[dict[str, Any]] = []
    for index, item in enumerate(value):
        if not isinstance(item, dict):
            raise _spec_error(f"spec.actions[{index}] must be an object")
        kind = item.get("type")
        if kind not in ACTION_TYPES:
            raise _spec_error(
                f"spec.actions[{index}].type must be one of {', '.join(ACTION_TYPES)}"
            )
        unknown = sorted(set(item) - ACTION_KEYS[kind])
        if unknown:
            raise _spec_error(f"unknown spec.actions[{index}] key(s): {', '.join(unknown)}")
        step: dict[str, Any] = {"type": kind}
        if kind == "wait":
            step["ms"] = _int_in_range(item.get("ms"), f"actions[{index}].ms", 0, 60_000)
        elif kind == "wait_for_selector":
            step["selector"] = _selector_value(item.get("selector"), f"actions[{index}].selector")
            step["timeout_ms"] = _int_in_range(
                item.get("timeout_ms", 5000), f"actions[{index}].timeout_ms", 1, 30_000
            )
        elif kind in ("click", "type"):
            step["selector"] = _selector_value(item.get("selector"), f"actions[{index}].selector")
            if kind == "type":
                text = item.get("text")
                if not isinstance(text, str) or len(text) > 4096:
                    raise _spec_error(
                        f"spec.actions[{index}].text must be a string of at most 4096 characters"
                    )
                if "\x00" in text or any(
                    ord(char) < 0x20 and char not in "\n\t" for char in text
                ):
                    raise _spec_error(f"spec.actions[{index}].text contains control characters")
                step["text"] = text
        elif kind == "scroll":
            step["x"] = _int_in_range(item.get("x", 0), f"actions[{index}].x", 0, 1_000_000)
            step["y"] = _int_in_range(item.get("y", 0), f"actions[{index}].y", 0, 1_000_000)
        elif kind == "eval":
            script = item.get("script")
            if not isinstance(script, str) or not script.strip() or len(script) > 8192:
                raise _spec_error(
                    f"spec.actions[{index}].script must be a non-empty string of at most 8192 characters"
                )
            step["script"] = script
        normalized.append(step)
    return normalized


def _normalize_headers(value: Any) -> dict[str, str]:
    if not isinstance(value, dict):
        raise _spec_error("spec.headers must be an object")
    if len(value) > 50:
        raise _spec_error("spec.headers can contain at most 50 headers")
    normalized: dict[str, str] = {}
    for key, item in value.items():
        name = str(key).strip()
        if not HEADER_NAME_RE.fullmatch(name):
            raise _spec_error(f"spec.headers has an invalid header name: {name!r}")
        if name.lower() in FORBIDDEN_HEADERS:
            raise _spec_error(f"spec.headers cannot set {name}; use cookies or the URL")
        if (
            not isinstance(item, str)
            or len(item) > 1024
            or any(char in item for char in "\r\n\x00")
        ):
            raise _spec_error(
                f"spec.headers[{name}] must be a single-line string of at most 1024 characters"
            )
        normalized[name] = item
    encoded = json.dumps(normalized, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(encoded) > 16 * 1024:
        raise _spec_error("spec.headers is larger than 16 KiB")
    return normalized


def _normalize_cookies(value: Any) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        raise _spec_error("spec.cookies must be a list")
    if len(value) > 50:
        raise _spec_error("spec.cookies can contain at most 50 cookies")
    normalized: list[dict[str, Any]] = []
    for index, item in enumerate(value):
        if not isinstance(item, dict):
            raise _spec_error(f"spec.cookies[{index}] must be an object")
        unknown = sorted(set(item) - {"name", "value", "domain", "path", "secure"})
        if unknown:
            raise _spec_error(f"unknown spec.cookies[{index}] key(s): {', '.join(unknown)}")
        name = item.get("name")
        if not isinstance(name, str) or not COOKIE_NAME_RE.fullmatch(name):
            raise _spec_error(f"spec.cookies[{index}].name is not a valid cookie name")
        text = item.get("value")
        if (
            not isinstance(text, str)
            or len(text) > 4096
            or any(char in text for char in "\r\n\x00")
        ):
            raise _spec_error(
                f"spec.cookies[{index}].value must be a single-line string of at most 4096 characters"
            )
        domain = item.get("domain")
        if domain is not None:
            if not isinstance(domain, str):
                raise _spec_error(f"spec.cookies[{index}].domain is not a valid host")
            trimmed_domain = domain.strip()
            cleaned_domain = (
                trimmed_domain[1:] if trimmed_domain.startswith(".") else trimmed_domain
            )
            if (
                not trimmed_domain
                or len(trimmed_domain) > 255
                or not COOKIE_DOMAIN_RE.fullmatch(cleaned_domain)
            ):
                raise _spec_error(f"spec.cookies[{index}].domain is not a valid host")
            domain = cleaned_domain
        path = item.get("path", "/")
        if (
            not isinstance(path, str)
            or not path.startswith("/")
            or len(path) > 255
            or any(ord(char) < 0x20 for char in path)
        ):
            raise _spec_error(
                f"spec.cookies[{index}].path must start with / and be at most 255 characters"
            )
        secure = _bool_value(item.get("secure", False), f"cookies[{index}].secure")
        cookie: dict[str, Any] = {
            "name": name,
            "value": text,
            "path": path,
            "secure": secure,
        }
        if domain is not None:
            cookie["domain"] = domain
        normalized.append(cookie)
    return normalized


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
    try:
        scale = float(scale_value)
    except OverflowError:
        raise _spec_error("spec.scale must be between 1 and 3") from None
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
    if "actions" in spec:
        actions = _normalize_actions(spec["actions"])
        if actions:
            normalized["actions"] = actions
    if "headers" in spec:
        headers = _normalize_headers(spec["headers"])
        if headers:
            normalized["headers"] = headers
    if "cookies" in spec:
        cookies = _normalize_cookies(spec["cookies"])
        if cookies:
            normalized["cookies"] = cookies
    if _bool_value(spec.get("capture_console", False), "capture_console"):
        normalized["capture_console"] = True
    if _bool_value(spec.get("capture_network", False), "capture_network"):
        normalized["capture_network"] = True
    return normalized, ("jpeg" if image_format == "jpeg" else "png")


def _normalize_serve(req: JobCreateRequest) -> dict[str, Any]:
    spec = dict(req.spec)
    _check_keys(spec, SERVE_KEYS, "serve")

    seconds_value = spec.get("serve_seconds", 600)
    if isinstance(seconds_value, bool) or not isinstance(seconds_value, (int, float)):
        raise _spec_error("spec.serve_seconds must be a number")
    try:
        seconds = float(seconds_value)
    except OverflowError:
        raise _spec_error("spec.serve_seconds must be between 10 and 3600") from None
    if not 10.0 <= seconds <= 3600.0:
        raise _spec_error("spec.serve_seconds must be between 10 and 3600")
    port = _int_in_range(spec.get("port", 0), "port", 0, 65535)
    if 0 < port < 1024:
        raise _spec_error("spec.port must be 0 or between 1024 and 65535")
    index = _relative_path(spec.get("index", "index.html"), "spec.index")
    token: str | None = None
    if "token" in spec:
        raw_token = spec["token"]
        if not isinstance(raw_token, str) or not SERVE_TOKEN_RE.fullmatch(raw_token):
            raise _spec_error(
                "spec.token must be 8 to 64 characters of letters, digits, _ or -"
            )
        token = raw_token
    normalized = {
        "serve_seconds": int(seconds) if seconds.is_integer() else seconds,
        "port": port,
        "index": index,
    }
    if token is not None:
        normalized["token"] = token
    return normalized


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
