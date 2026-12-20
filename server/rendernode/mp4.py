"""MP4 container validation without an FFmpeg dependency.

This is deliberately a structural check, not a decoder. The iPhone verifies the
output with AVFoundation before uploading; the PC server then checks that the
received bytes are a complete ISO BMFF/MP4 file with an ``ftyp`` brand, a ``moov``
with a movie header and at least one track, a positive duration, and at least one
media-data box. This catches HTML error pages, truncated uploads and accidental
non-MP4 output while keeping the server lightweight.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass
from pathlib import Path

MAX_BOXES = 200_000
_MP4_BRANDS = {
    b"isom",
    b"iso2",
    b"iso3",
    b"iso4",
    b"iso5",
    b"iso6",
    b"mp41",
    b"mp42",
    b"avc1",
    b"hvc1",
    b"hev1",
    b"m4v ",
    b"qt  ",
}
_CONTAINER_BOXES = {b"moov", b"trak", b"mdia", b"minf", b"stbl", b"edts", b"udta", b"mvex"}


class MP4ValidationError(ValueError):
    """Raised when a file is not a complete MP4 container."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass(frozen=True)
class MP4Info:
    size_bytes: int
    brands: tuple[str, ...]
    timescale: int
    duration_seconds: float
    top_level_boxes: tuple[str, ...]
    track_count: int
    mdat_bytes: int


def _read_box_header(file, offset: int, file_size: int) -> tuple[int, bytes, int] | None:
    if offset == file_size:
        return None
    if file_size - offset < 8:
        raise MP4ValidationError("MP4_TRUNCATED", "truncated MP4 box header")
    header = file.read(8)
    if len(header) != 8:
        raise MP4ValidationError("MP4_TRUNCATED", "truncated MP4 box header")
    size32, box_type = struct.unpack(">I4s", header)
    header_size = 8
    if size32 == 1:
        extended = file.read(8)
        if len(extended) != 8:
            raise MP4ValidationError("MP4_TRUNCATED", "truncated extended box header")
        box_size = struct.unpack(">Q", extended)[0]
        header_size = 16
    elif size32 == 0:
        box_size = file_size - offset
    else:
        box_size = size32
    if box_size < header_size:
        raise MP4ValidationError("MP4_INVALID_BOX", f"invalid {box_type!r} box size")
    if offset + box_size > file_size:
        raise MP4ValidationError("MP4_TRUNCATED", f"{box_type!r} box extends beyond end of file")
    return box_size, box_type, header_size


def _iter_boxes(file, start: int, end: int):
    offset = start
    count = 0
    while offset < end:
        count += 1
        if count > MAX_BOXES:
            raise MP4ValidationError("MP4_TOO_COMPLEX", "too many MP4 boxes")
        file.seek(offset)
        header = _read_box_header(file, offset, end)
        if header is None:
            break
        box_size, box_type, header_size = header
        yield offset, box_size, box_type, header_size
        offset += box_size


def _parse_mvhd(payload: bytes) -> tuple[int, float]:
    if len(payload) < 20:
        raise MP4ValidationError("MP4_MISSING_MVHD", "mvhd box is too short")
    version = payload[0]
    if version == 0:
        if len(payload) < 20:
            raise MP4ValidationError("MP4_MISSING_MVHD", "mvhd version 0 is too short")
        timescale, duration = struct.unpack(">II", payload[12:20])
        if duration == 0xFFFFFFFF:
            duration = 0
    elif version == 1:
        if len(payload) < 32:
            raise MP4ValidationError("MP4_MISSING_MVHD", "mvhd version 1 is too short")
        timescale, duration = struct.unpack(">IQ", payload[20:32])
    else:
        raise MP4ValidationError("MP4_INVALID_MVHD", f"unsupported mvhd version {version}")
    if timescale <= 0:
        raise MP4ValidationError("MP4_INVALID_MVHD", "movie timescale is zero")
    if duration <= 0:
        raise MP4ValidationError("MP4_INVALID_MVHD", "movie duration is zero")
    return int(timescale), float(duration) / float(timescale)


def _inspect_moov(file, start: int, end: int) -> tuple[int, int, float, int]:
    track_count = 0
    timescale = 0
    duration = 0.0
    found_mvhd = False
    for offset, box_size, box_type, header_size in _iter_boxes(file, start, end):
        payload_start = offset + header_size
        payload_len = box_size - header_size
        if box_type == b"mvhd":
            if payload_len > 2_000_000:
                raise MP4ValidationError("MP4_INVALID_MVHD", "mvhd box is unreasonably large")
            file.seek(payload_start)
            timescale, duration = _parse_mvhd(file.read(payload_len))
            found_mvhd = True
        elif box_type == b"trak":
            track_count += 1
        elif box_type in _CONTAINER_BOXES:
            # Nested containers are validated for bounds by _iter_boxes only at
            # the top level; their contents are not needed for this check.
            continue
    if not found_mvhd:
        raise MP4ValidationError("MP4_MISSING_MVHD", "moov has no movie header")
    if track_count < 1:
        raise MP4ValidationError("MP4_MISSING_TRACK", "moov has no tracks")
    return track_count, timescale, duration, 0


def validate_mp4_bytes(data: bytes) -> MP4Info:
    """Validate a byte string (useful for tests and small buffers)."""

    import io

    return _validate_stream(io.BytesIO(data), len(data))


def validate_mp4_file(path: str | Path) -> MP4Info:
    """Validate an MP4 file on disk.

    Raises:
        MP4ValidationError: if the container is incomplete, malformed, has no
            usable tracks or reports a non-positive duration.
    """

    file_path = Path(path)
    if not file_path.is_file():
        raise MP4ValidationError("MP4_MISSING", "output file does not exist")
    size = file_path.stat().st_size
    if size < 32:
        raise MP4ValidationError("MP4_TRUNCATED", "output file is too short")
    with file_path.open("rb") as file:
        return _validate_stream(file, size)


def _validate_stream(file, size: int) -> MP4Info:
    brands: list[str] = []
    top_boxes: list[str] = []
    ftyp_seen = False
    moov_seen = False
    track_count = 0
    timescale = 0
    duration = 0.0
    mdat_bytes = 0
    ftyp_payload: bytes | None = None

    for offset, box_size, box_type, header_size in _iter_boxes(file, 0, size):
        type_name = box_type.decode("latin-1", errors="replace")
        top_boxes.append(type_name)
        payload_start = offset + header_size
        payload_len = box_size - header_size
        if len(top_boxes) > MAX_BOXES:
            raise MP4ValidationError("MP4_TOO_COMPLEX", "too many top-level MP4 boxes")

        if box_type == b"ftyp":
            if ftyp_seen:
                raise MP4ValidationError("MP4_INVALID_FTYP", "duplicate ftyp box")
            ftyp_seen = True
            if payload_len < 8 or payload_len > 4096:
                raise MP4ValidationError("MP4_INVALID_FTYP", "invalid ftyp box size")
            file.seek(payload_start)
            ftyp_payload = file.read(payload_len)
            major = ftyp_payload[0:4]
            brands.append(major.decode("latin-1", errors="replace"))
            for index in range(8, len(ftyp_payload) - 3, 4):
                brand = ftyp_payload[index : index + 4]
                if brand not in (b"\x00\x00\x00\x00",):
                    brands.append(brand.decode("latin-1", errors="replace"))
        elif box_type == b"moov":
            if moov_seen:
                raise MP4ValidationError("MP4_INVALID_MOOV", "duplicate moov box")
            moov_seen = True
            found_tracks, found_timescale, found_duration, _ = _inspect_moov(
                file, payload_start, payload_start + payload_len
            )
            track_count += found_tracks
            timescale = found_timescale
            duration = found_duration
        elif box_type == b"mdat":
            if payload_len <= 0:
                raise MP4ValidationError("MP4_EMPTY_MDAT", "mdat box has no payload")
            mdat_bytes += payload_len
        elif box_type == b"free" or box_type == b"skip":
            continue
        else:
            # Unknown top-level boxes are legal in ISO BMFF (e.g. uuid, wide,
            # mfra). Their bounds were already checked by the box iterator.
            continue

    if not ftyp_seen:
        raise MP4ValidationError("MP4_MISSING_FTYP", "MP4 has no ftyp box")
    if ftyp_payload is not None:
        major_brand = ftyp_payload[0:4]
        if major_brand not in _MP4_BRANDS and not major_brand.startswith(b"3g"):
            # A few encoders use private brands; keep them only when the file
            # otherwise looks like MP4. A clearly wrong brand is a strong signal
            # that an HTML or JSON response was uploaded by mistake.
            if not major_brand[:1].isalnum():
                raise MP4ValidationError("MP4_INVALID_FTYP", "ftyp has an invalid brand")
    if not moov_seen:
        raise MP4ValidationError("MP4_MISSING_MOOV", "MP4 has no moov box")
    if track_count < 1:
        raise MP4ValidationError("MP4_MISSING_TRACK", "MP4 has no tracks")
    if duration <= 0:
        raise MP4ValidationError("MP4_INVALID_MVHD", "MP4 duration is not positive")
    if mdat_bytes <= 0:
        raise MP4ValidationError("MP4_MISSING_MDAT", "MP4 has no media data")
    if not top_boxes or top_boxes[0] != "ftyp":
        raise MP4ValidationError("MP4_INVALID_LAYOUT", "ftyp must be the first box")

    return MP4Info(
        size_bytes=size,
        brands=tuple(brands),
        timescale=timescale,
        duration_seconds=duration,
        top_level_boxes=tuple(top_boxes),
        track_count=track_count,
        mdat_bytes=mdat_bytes,
    )
