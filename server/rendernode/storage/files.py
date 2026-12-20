"""Filesystem helpers and HTTP range streaming."""

from __future__ import annotations

import hashlib
import math
import os
import re
import threading
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

import anyio
from fastapi.responses import StreamingResponse

from ..errors import ApiError

_READ_CHUNK = 1024 * 1024
_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


@dataclass(frozen=True)
class RangeRequest:
    start: int
    end: int
    total: int

    @property
    def length(self) -> int:
        return self.end - self.start + 1

    @property
    def content_range(self) -> str:
        return f"bytes {self.start}-{self.end}/{self.total}"


def chunk_count_for(size: int, chunk_size: int) -> int:
    if size <= 0:
        raise ApiError(422, "VALIDATION_ERROR", "file size must be positive")
    if chunk_size <= 0:
        raise ApiError(422, "VALIDATION_ERROR", "chunk size must be positive")
    return int(math.ceil(size / chunk_size))


def chunk_size_for(size: int, chunk_size: int, index: int) -> int:
    """Expected byte length of a zero-based chunk index."""

    if index < 0 or index >= chunk_count_for(size, chunk_size):
        raise ApiError(416, "INVALID_CHUNK", "chunk index is outside the file")
    offset = index * chunk_size
    return min(chunk_size, size - offset)


def compute_sha256(path: str | Path, *, chunk_size: int = 1024 * 1024) -> str:
    """Hash a file without loading it into memory."""

    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while True:
            block = file.read(chunk_size)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def missing_ranges(chunk_count: int, received: set[int] | list[int]) -> list[dict[str, int]]:
    """Collapse missing chunk indices into ``{start, end}`` inclusive ranges."""

    received_set = {int(index) for index in received}
    missing = [index for index in range(chunk_count) if index not in received_set]
    if not missing:
        return []
    ranges: list[dict[str, int]] = []
    start = previous = missing[0]
    for index in missing[1:]:
        if index == previous + 1:
            previous = index
            continue
        ranges.append({"start": start, "end": previous})
        start = previous = index
    ranges.append({"start": start, "end": previous})
    return ranges


def parse_range_header(header: str, total: int) -> RangeRequest:
    """Parse a single HTTP byte range. Multi-range requests are rejected."""

    value = header.strip()
    match = _RANGE_RE.fullmatch(value)
    if not match:
        raise ApiError(
            416,
            "INVALID_RANGE",
            "only a single byte range is supported",
            headers={"Content-Range": f"bytes */{total}"},
        )
    start_text, end_text = match.groups()
    if start_text == "" and end_text == "":
        raise ApiError(
            416,
            "INVALID_RANGE",
            "invalid byte range",
            headers={"Content-Range": f"bytes */{total}"},
        )
    if start_text == "":
        suffix = int(end_text)
        if suffix <= 0:
            raise ApiError(
                416,
                "INVALID_RANGE",
                "suffix range must be positive",
                headers={"Content-Range": f"bytes */{total}"},
            )
        start = max(0, total - suffix)
        end = total - 1
    else:
        start = int(start_text)
        end = int(end_text) if end_text else total - 1
        if end < start:
            raise ApiError(
                416,
                "INVALID_RANGE",
                "range end is before range start",
                headers={"Content-Range": f"bytes */{total}"},
            )
        if start >= total:
            raise ApiError(
                416,
                "RANGE_NOT_SATISFIABLE",
                "range starts beyond the end of the file",
                headers={"Content-Range": f"bytes */{total}"},
            )
        end = min(end, total - 1)
    if total <= 0:
        raise ApiError(416, "RANGE_NOT_SATISFIABLE", "file is empty")
    return RangeRequest(start=start, end=end, total=total)


def ensure_readable_file(path: str | Path, *, label: str = "file") -> Path:
    file_path = Path(path)
    if not file_path.is_file():
        raise ApiError(404, "FILE_MISSING", f"{label} is no longer present on the server")
    return file_path


def _read_block(path: Path, start: int, length: int) -> bytes:
    with path.open("rb") as file:
        file.seek(start)
        return file.read(length)


async def _range_stream(path: Path, start: int, length: int):
    """Async generator that reads only the requested bytes in 1 MiB blocks."""

    async with await anyio.open_file(path, "rb") as file:
        await file.seek(start)
        remaining = length
        while remaining > 0:
            block = await file.read(min(_READ_CHUNK, remaining))
            if not block:
                break
            remaining -= len(block)
            yield block


def file_stream_response(
    path: str | Path,
    *,
    filename: str | None = None,
    media_type: str = "application/octet-stream",
    range_header: str | None = None,
    etag: str | None = None,
) -> StreamingResponse:
    """Return a streaming response with single-range support.

    The response leaves file handles to the generator, so a client disconnect
    closes the file promptly. ``Content-Length`` is always explicit except for
    an unsatisfiable range, which raises a typed 416.
    """

    file_path = ensure_readable_file(path)
    total = file_path.stat().st_size
    start = 0
    end = total - 1
    status_code = 200
    headers: dict[str, str] = {
        "Accept-Ranges": "bytes",
        "Content-Length": str(total),
        "Cache-Control": "no-store",
    }
    if etag:
        headers["ETag"] = f'"{etag}"'
    if filename:
        headers["Content-Disposition"] = f"attachment; filename*=UTF-8''{quote(filename)}"
    if range_header:
        requested = parse_range_header(range_header, total)
        start, end = requested.start, requested.end
        status_code = 206
        headers["Content-Range"] = requested.content_range
        headers["Content-Length"] = str(requested.length)

    return StreamingResponse(
        _range_stream(file_path, start, end - start + 1 if total else 0),
        status_code=status_code,
        headers=headers,
        media_type=media_type,
    )


class FileLockRegistry:
    """Per-path locks for upload chunk writes (avoids interleaved seeks)."""

    def __init__(self) -> None:
        self._guard = threading.Lock()
        self._locks: dict[str, threading.RLock] = {}

    def lock_for(self, upload_id: str) -> threading.RLock:
        with self._guard:
            lock = self._locks.get(upload_id)
            if lock is None:
                lock = threading.RLock()
                self._locks[upload_id] = lock
            return lock
