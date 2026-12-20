"""Backward-friendly enums for the RenderNode protocol."""

from __future__ import annotations

from enum import StrEnum


class JobState(StrEnum):
    QUEUED = "queued"
    CLAIMED = "claimed"
    PROCESSING = "processing"
    UPLOADING = "uploading"
    COMPLETED = "completed"
    FAILED = "failed"
    CANCELED = "canceled"


ACTIVE_JOB_STATES = (JobState.CLAIMED.value, JobState.PROCESSING.value, JobState.UPLOADING.value)
TERMINAL_JOB_STATES = (JobState.COMPLETED.value, JobState.FAILED.value, JobState.CANCELED.value)


class JobType(StrEnum):
    TRANSCODE = "transcode"
    H264 = "h264"
    HEVC = "hevc"
    RESIZE = "resize"
    BITRATE = "bitrate"
    MUX = "mux"
    COMPRESS = "compress"


class Codec(StrEnum):
    H264 = "h264"
    HEVC = "hevc"
    COPY = "copy"


class UploadKind(StrEnum):
    INPUT = "input"
    OUTPUT = "output"


class UploadState(StrEnum):
    UPLOADING = "uploading"
    COMPLETE = "complete"
    FAILED = "failed"
