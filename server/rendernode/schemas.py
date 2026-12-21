"""Pydantic request schemas for the HTTP API."""

from __future__ import annotations

import json
import re
from typing import Any, Literal
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

from .security import sanitize_filename, validate_hex_sha256

_SAFE_ID = re.compile(r"^[A-Za-z0-9_-]{8,80}$")


def clean_url(value: str) -> str:
    """Validate an http(s) URL used by the web job kinds."""

    if not isinstance(value, str):
        raise ValueError("url must be a string")
    cleaned = value.strip()
    if not cleaned:
        raise ValueError("url is empty")
    if len(cleaned) > 2048:
        raise ValueError("url is longer than 2048 characters")
    if any(ord(char) < 0x20 or ord(char) == 0x7F for char in cleaned):
        raise ValueError("url contains control characters")
    if any(char.isspace() for char in cleaned):
        raise ValueError("url contains whitespace")
    try:
        parsed = urlsplit(cleaned)
    except ValueError as exc:
        raise ValueError("url is not valid") from exc
    if parsed.scheme.lower() not in ("http", "https"):
        raise ValueError("url must start with http:// or https://")
    if not parsed.hostname:
        raise ValueError("url must include a host")
    return cleaned


class ApiModel(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)


class CodecCapability(BaseModel):
    model_config = ConfigDict(extra="ignore")
    encode: bool = False
    hardware_encode: bool = False
    decode: bool = False
    hardware_decode: bool = False


class EncoderInfo(BaseModel):
    model_config = ConfigDict(extra="ignore")
    codec: str
    hardware: bool = False
    id: str = ""
    name: str = ""


class WorkerCapabilities(BaseModel):
    model_config = ConfigDict(extra="ignore")
    codecs: dict[str, CodecCapability] = Field(default_factory=dict)
    encoders: list[EncoderInfo] = Field(default_factory=list)
    supports_mux: bool = False
    supports_shot: bool = False
    supports_serve: bool = False
    supports_view: bool = False
    max_long_edge: int | None = Field(default=None, ge=16, le=16384)
    max_short_edge: int | None = Field(default=None, ge=16, le=16384)
    preferred_codec: Literal["h264", "hevc"] | None = None
    hardware_only: bool = False
    hardware_encoding_mode: Literal["prefer", "require", "off"] = "prefer"
    preferred_codec: Literal["h264", "hevc"] | None = None
    thermal_state: str | None = None
    low_power_mode: bool = False
    device_model: str | None = None
    os_version: str | None = None
    app_version: str | None = None

    @field_validator("codecs", mode="before")
    @classmethod
    def _normalize_codecs(cls, value: Any) -> dict[str, Any]:
        if value is None:
            return {}
        if not isinstance(value, dict):
            raise ValueError("codecs must be an object keyed by codec name")
        normalized: dict[str, Any] = {}
        for key, item in value.items():
            name = str(key).strip().lower()
            if name not in {"h264", "hevc"}:
                continue
            normalized[name] = item
        return normalized

    @model_validator(mode="after")
    def _normalize_edges(self) -> "WorkerCapabilities":
        if self.max_long_edge is not None and self.max_short_edge is None:
            self.max_short_edge = self.max_long_edge
        if self.max_short_edge is not None and self.max_long_edge is None:
            self.max_long_edge = self.max_short_edge
        if (
            self.max_long_edge is not None
            and self.max_short_edge is not None
            and self.max_short_edge > self.max_long_edge
        ):
            self.max_long_edge, self.max_short_edge = self.max_short_edge, self.max_long_edge
        return self


class PairCompleteRequest(ApiModel):
    code: str = Field(min_length=6, max_length=6)
    worker_name: str = Field(min_length=1, max_length=80)
    model: str = Field(default="", max_length=80)
    os_version: str = Field(default="", max_length=80)
    app_version: str = Field(default="", max_length=40)
    protocol_version: int = Field(default=1, ge=1, le=100)

    @field_validator("code")
    @classmethod
    def _digits(cls, value: str) -> str:
        if not value.isdigit():
            raise ValueError("pairing code must be six digits")
        return value


class WorkerRegisterRequest(ApiModel):
    name: str | None = Field(default=None, max_length=80)
    model: str = Field(default="", max_length=80)
    os_version: str = Field(default="", max_length=80)
    app_version: str = Field(default="", max_length=40)
    protocol_version: int = Field(default=1, ge=1, le=100)
    capabilities: WorkerCapabilities = Field(default_factory=WorkerCapabilities)
    thermal_state: str | None = Field(default=None, max_length=40)
    battery_level: float | None = Field(default=None, ge=-1, le=1)
    is_charging: bool | None = None
    low_power_mode: bool | None = None
    availability: Literal["idle", "busy", "paused"] = "idle"


class WorkerHeartbeatRequest(ApiModel):
    availability: Literal["idle", "busy", "paused"] | None = None
    thermal_state: str | None = Field(default=None, max_length=40)
    battery_level: float | None = Field(default=None, ge=-1, le=1)
    is_charging: bool | None = None
    low_power_mode: bool | None = None
    current_job_id: str | None = Field(default=None, max_length=80)
    lease_token: str | None = Field(default=None, max_length=200)
    capabilities: WorkerCapabilities | None = None
    app_state: str | None = Field(default=None, max_length=40)


class ProgressRequest(ApiModel):
    progress: float = Field(ge=0, le=1)
    stage: Literal[
        "downloading",
        "loading",
        "capturing",
        "validating",
        "serving",
        "viewing",
        "encoding",
        "verifying",
        "uploading",
        "completed",
    ] = "encoding"
    stage_progress: float = Field(ge=0, le=1)
    encoded_seconds: float | None = Field(default=None, ge=0)
    total_seconds: float | None = Field(default=None, gt=0)
    speed: float | None = Field(default=None, ge=0)
    eta_seconds: float | None = Field(default=None, ge=0)
    uploaded_bytes: int | None = Field(default=None, ge=0)
    output_bytes: int | None = Field(default=None, ge=0)
    served_url: str | None = Field(default=None, max_length=2048)
    diagnostics: dict[str, Any] | None = None

    @field_validator("served_url")
    @classmethod
    def _check_served_url(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return clean_url(value)

    @field_validator("diagnostics")
    @classmethod
    def _check_diagnostics(cls, value: dict[str, Any] | None) -> dict[str, Any] | None:
        if value is None:
            return None
        if len(value) > 50:
            raise ValueError("diagnostics can contain at most 50 keys")
        encoded = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if len(encoded) > 32 * 1024:
            raise ValueError("diagnostics is larger than 32 KiB")
        return value

    @model_validator(mode="after")
    def _check_encoding_fields(self) -> "ProgressRequest":
        if self.encoded_seconds is not None and self.total_seconds is not None:
            if self.encoded_seconds > self.total_seconds + 0.5:
                raise ValueError("encoded_seconds cannot exceed total_seconds")
        return self


class CompleteRequest(ApiModel):
    output_upload_id: str | None = Field(default=None, max_length=80)


class ServeExtendRequest(ApiModel):
    seconds: int = Field(ge=10, le=3600)


class FailRequest(ApiModel):
    code: str = Field(min_length=3, max_length=64)
    message: str = Field(min_length=1, max_length=1200)
    retryable: bool = False


class NextJobRequest(ApiModel):
    wait_seconds: float = Field(default=0.0, ge=0, le=30)


class ReleaseRequest(ApiModel):
    reason: str = Field(default="released", min_length=1, max_length=120)


class AudioSettings(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    mode: Literal["aac", "copy", "none"] = "aac"
    bitrate_kbps: int | None = Field(default=None, ge=16, le=512)
    channels: int | None = Field(default=None, ge=1, le=8)

    @model_validator(mode="after")
    def _check_mode_fields(self) -> "AudioSettings":
        if self.mode == "aac":
            if self.bitrate_kbps is None:
                self.bitrate_kbps = 192
            if self.channels is None:
                self.channels = 2
            if self.channels not in (1, 2):
                raise ValueError("AAC audio supports 1 or 2 channels in this version")
        return self


class JobCreateRequest(ApiModel):
    input_upload_id: str | None = Field(default=None, max_length=80)
    input_path: str | None = Field(default=None, max_length=4096)
    url: str | None = Field(default=None, max_length=2048)
    job_type: Literal[
        "transcode",
        "h264",
        "hevc",
        "resize",
        "bitrate",
        "mux",
        "compress",
        "web_shot",
        "serve",
        "view",
    ] = "transcode"
    codec: Literal["h264", "hevc", "copy", "none"] = "h264"
    resolution: str = "source"
    fps: int | Literal["source"] | None = "source"
    quality: Literal["low", "medium", "high"] | None = None
    video_bitrate_kbps: int | None = Field(default=None, ge=100, le=300_000)
    audio: AudioSettings | None = None
    priority: int = Field(default=0, ge=0, le=10)
    metadata: dict[str, Any] = Field(default_factory=dict)
    max_attempts: int = Field(default=2, ge=1, le=5)
    require_hardware: bool = False
    allow_upscale: bool = False
    output_name: str | None = Field(default=None, max_length=140)
    spec: dict[str, Any] = Field(default_factory=dict)

    @field_validator("input_upload_id")
    @classmethod
    def _check_upload_id(cls, value: str | None) -> str | None:
        if value is None:
            return None
        if not _SAFE_ID.fullmatch(value):
            raise ValueError("input_upload_id is not a valid upload id")
        return value

    @field_validator("input_path")
    @classmethod
    def _check_input_path(cls, value: str | None) -> str | None:
        if value is None:
            return None
        if "\x00" in value:
            raise ValueError("input_path contains a NUL byte")
        return value

    @field_validator("fps")
    @classmethod
    def _check_fps(cls, value: Any) -> Any:
        if isinstance(value, str):
            lowered = value.strip().lower()
            if lowered == "source":
                return "source"
            if lowered.isdigit():
                value = int(lowered)
            else:
                raise ValueError("fps must be 'source' or an integer")
        if isinstance(value, int) and not isinstance(value, bool):
            if not 1 <= value <= 120:
                raise ValueError("fps must be between 1 and 120")
            return value
        if value is None:
            return "source"
        raise ValueError("fps must be 'source' or an integer")

    @field_validator("url")
    @classmethod
    def _check_url(cls, value: str | None) -> str | None:
        if value is None:
            return None
        return clean_url(value)

    @field_validator("output_name")
    @classmethod
    def _check_output_name(cls, value: str | None) -> str | None:
        if value is None:
            return None
        cleaned = sanitize_filename(value)
        if not cleaned:
            raise ValueError("output_name is empty")
        return cleaned

    @field_validator("metadata")
    @classmethod
    def _check_metadata(cls, value: dict[str, Any]) -> dict[str, Any]:
        if len(value) > 100:
            raise ValueError("metadata can contain at most 100 keys")
        encoded = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if len(encoded) > 16 * 1024:
            raise ValueError("metadata is larger than 16 KiB")
        return value

    @field_validator("spec")
    @classmethod
    def _check_spec(cls, value: dict[str, Any]) -> dict[str, Any]:
        if len(value) > 40:
            raise ValueError("spec can contain at most 40 keys")
        encoded = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if len(encoded) > 16 * 1024:
            raise ValueError("spec is larger than 16 KiB")
        return value

    @model_validator(mode="after")
    def _check_input_source(self) -> "JobCreateRequest":
        if self.job_type == "web_shot":
            if self.input_upload_id or self.input_path:
                raise ValueError("a web_shot job does not take an input_upload_id or input_path")
            spec_url = self.spec.get("url")
            if not self.url and not spec_url:
                raise ValueError("a web_shot job needs a url in spec or the url field")
            if self.url and spec_url:
                if not isinstance(spec_url, str) or clean_url(spec_url) != self.url:
                    raise ValueError("the web_shot spec.url and url field must match")
            return self
        if self.job_type == "view":
            if self.input_upload_id or self.input_path:
                raise ValueError("a view job does not take an input_upload_id or input_path")
            if not self.url:
                raise ValueError("a view job needs a url")
            return self
        if self.job_type == "serve":
            if not self.input_upload_id:
                raise ValueError("a serve job needs an input_upload_id")
            if self.input_path or self.url:
                raise ValueError("a serve job does not take an input_path or url")
            return self
        if self.url is not None:
            raise ValueError("only web_shot, serve and view jobs take a url")
        if bool(self.input_upload_id) == bool(self.input_path):
            raise ValueError("provide exactly one of input_upload_id or input_path")
        return self


class InputUploadInitRequest(ApiModel):
    filename: str = Field(min_length=1, max_length=255)
    size_bytes: int = Field(gt=0)
    sha256: str = Field(min_length=64, max_length=64)

    @field_validator("filename")
    @classmethod
    def _safe_filename(cls, value: str) -> str:
        return sanitize_filename(value)

    @field_validator("sha256")
    @classmethod
    def _sha(cls, value: str) -> str:
        checked = validate_hex_sha256(value)
        assert checked is not None
        return checked


class OutputUploadInitRequest(ApiModel):
    filename: str = Field(min_length=1, max_length=255)
    size_bytes: int = Field(gt=0)
    sha256: str = Field(min_length=64, max_length=64)
    restart: bool = False

    @field_validator("filename")
    @classmethod
    def _safe_filename(cls, value: str) -> str:
        return sanitize_filename(value)

    @field_validator("sha256")
    @classmethod
    def _sha(cls, value: str) -> str:
        checked = validate_hex_sha256(value)
        assert checked is not None
        return checked


class PairCodeRequest(ApiModel):
    ttl_seconds: float = Field(default=600.0, gt=0, le=3600)
