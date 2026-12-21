"""RenderNode: distributed video encoding for iPhone workers.

The package exposes ``RenderNodeClient`` for Python agents on the PC, plus the
FastAPI application factory used by the server CLI.
"""

from .config import Settings
from .client import (
    LocalFallbackResult,
    RenderNodeClient,
    RenderNodeError,
    RenderNodeJobError,
    RenderNodeTimeoutError,
    WorkerInfo,
)

__all__ = [
    "LocalFallbackResult",
    "RenderNodeClient",
    "RenderNodeError",
    "RenderNodeJobError",
    "RenderNodeTimeoutError",
    "Settings",
    "WorkerInfo",
]

__version__ = "0.10.0"
PROTOCOL_VERSION = 1
