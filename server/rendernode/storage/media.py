"""Structural validation for non-video outputs and ZIP inputs.

The iPhone is the authority on what a real screenshot or site archive contains;
the PC server re-checks the bytes it receives so a truncated upload, an HTML
error page or a path-traversal ZIP cannot be published as a finished result.
Every check uses only the standard library.
"""

from __future__ import annotations

import json
import stat
import struct
import zipfile
import zlib
from pathlib import Path

from ..mp4 import MP4ValidationError, validate_mp4_file

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
MAX_PNG_CHUNKS = 200_000
MAX_ZIP_ENTRIES = 20_000
MAX_ZIP_UNPACKED_BYTES = 512 * 1024 * 1024
MAX_JSON_BYTES = 16 * 1024 * 1024

OUTPUT_MEDIA_TYPES = {
    "mp4": "video/mp4",
    "png": "image/png",
    "jpeg": "image/jpeg",
    "zip": "application/zip",
    "json": "application/json",
}

_JPEG_SOF_MARKERS = {
    0xC0, 0xC1, 0xC2, 0xC3,
    0xC5, 0xC6, 0xC7,
    0xC9, 0xCA, 0xCB,
    0xCD, 0xCE, 0xCF,
}


class MediaValidationError(ValueError):
    """Raised when uploaded bytes are not the declared kind of media."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _checked_file(path: str | Path, label: str) -> tuple[Path, int]:
    file_path = Path(path)
    if not file_path.is_file():
        raise MediaValidationError("OUTPUT_MISSING", f"{label} output file does not exist")
    try:
        size = file_path.stat().st_size
    except OSError as exc:
        raise MediaValidationError("OUTPUT_UNREADABLE", f"{label} output file cannot be read") from exc
    return file_path, size


def validate_png_file(path: str | Path) -> None:
    file_path, size = _checked_file(path, "PNG")
    if size < len(PNG_SIGNATURE) + 25:
        raise MediaValidationError("PNG_INVALID", "PNG file is too small")
    with file_path.open("rb") as file:
        if file.read(8) != PNG_SIGNATURE:
            raise MediaValidationError("PNG_INVALID", "file does not start with the PNG signature")
        offset = 8
        chunk_count = 0
        saw_iend = False
        while offset < size:
            file.seek(offset)
            header = file.read(8)
            if len(header) != 8:
                raise MediaValidationError("PNG_TRUNCATED", "truncated PNG chunk header")
            length, chunk_type = struct.unpack(">I4s", header)
            if length > 0x7FFFFFFF:
                raise MediaValidationError("PNG_INVALID", "PNG chunk length is out of range")
            data_end = offset + 8 + length
            if data_end + 4 > size:
                raise MediaValidationError(
                    "PNG_TRUNCATED",
                    f"PNG chunk {chunk_type!r} extends beyond the end of the file",
                )
            if chunk_count == 0:
                if chunk_type != b"IHDR" or length != 13:
                    raise MediaValidationError(
                        "PNG_INVALID", "PNG file must start with a 13-byte IHDR chunk"
                    )
                ihdr = file.read(13)
                if len(ihdr) != 13:
                    raise MediaValidationError("PNG_TRUNCATED", "truncated PNG IHDR chunk")
                width, height = struct.unpack(">II", ihdr[:8])
                if width == 0 or height == 0:
                    raise MediaValidationError("PNG_INVALID", "PNG image has zero width or height")
            elif chunk_type == b"IHDR":
                raise MediaValidationError("PNG_INVALID", "PNG file contains more than one IHDR chunk")
            if chunk_type == b"IEND":
                if length != 0:
                    raise MediaValidationError("PNG_INVALID", "PNG IEND chunk must be empty")
                if data_end + 4 != size:
                    raise MediaValidationError("PNG_INVALID", "PNG file has data after IEND")
                saw_iend = True
                break
            chunk_count += 1
            if chunk_count > MAX_PNG_CHUNKS:
                raise MediaValidationError("PNG_INVALID", "PNG file has too many chunks")
            offset = data_end + 4
        if not saw_iend:
            raise MediaValidationError("PNG_TRUNCATED", "PNG file has no IEND chunk")


def validate_jpeg_file(path: str | Path) -> None:
    file_path, size = _checked_file(path, "JPEG")
    if size < 4:
        raise MediaValidationError("JPEG_INVALID", "JPEG file is too small")
    with file_path.open("rb") as file:
        if file.read(2) != b"\xff\xd8":
            raise MediaValidationError("JPEG_INVALID", "file does not start with JPEG SOI")
        offset = 2
        saw_sof = False
        saw_sos = False
        while offset < size:
            file.seek(offset)
            prefix = file.read(1)
            if not prefix:
                break
            if prefix != b"\xff":
                raise MediaValidationError("JPEG_INVALID", "expected a JPEG marker prefix")
            while True:
                marker = file.read(1)
                if not marker:
                    raise MediaValidationError("JPEG_TRUNCATED", "truncated JPEG marker")
                if marker != b"\xff":
                    break
            code = marker[0]
            offset = file.tell()
            if code == 0x00 or code == 0xD8:
                raise MediaValidationError("JPEG_INVALID", f"unexpected JPEG marker 0xFF{code:02X}")
            if code == 0xD9:
                raise MediaValidationError("JPEG_INVALID", "JPEG file reached EOI before any scan data")
            if code == 0xDA:
                saw_sos = True
                break
            if code == 0x01 or 0xD0 <= code <= 0xD7:
                continue
            if offset + 2 > size:
                raise MediaValidationError("JPEG_TRUNCATED", "truncated JPEG segment length")
            length_bytes = file.read(2)
            if len(length_bytes) != 2:
                raise MediaValidationError("JPEG_TRUNCATED", "truncated JPEG segment length")
            (segment_length,) = struct.unpack(">H", length_bytes)
            if segment_length < 2:
                raise MediaValidationError("JPEG_INVALID", "invalid JPEG segment length")
            segment_end = offset + segment_length
            if segment_end > size:
                raise MediaValidationError(
                    "JPEG_TRUNCATED", "JPEG segment extends beyond the end of the file"
                )
            if code in _JPEG_SOF_MARKERS:
                if segment_length < 9:
                    raise MediaValidationError("JPEG_INVALID", "JPEG SOF segment is too short")
                sof = file.read(7)
                if len(sof) != 7:
                    raise MediaValidationError("JPEG_TRUNCATED", "truncated JPEG SOF segment")
                height, width = struct.unpack(">HH", sof[1:5])
                components = sof[5]
                if components < 1 or segment_length < 8 + 3 * components:
                    raise MediaValidationError("JPEG_INVALID", "JPEG SOF segment is malformed")
                if width == 0 or height == 0:
                    raise MediaValidationError("JPEG_INVALID", "JPEG image has zero width or height")
                saw_sof = True
            offset = segment_end
        if not saw_sos or not saw_sof:
            raise MediaValidationError("JPEG_INVALID", "JPEG file has no SOF or SOS segment")
        file.seek(size - 2)
        if file.read(2) != b"\xff\xd9":
            raise MediaValidationError("JPEG_INVALID", "JPEG file does not end with EOI")


def _check_zip_entry_name(name: str) -> None:
    if not name:
        raise MediaValidationError("ZIP_UNSAFE_PATH", "ZIP entry has an empty name")
    if "\x00" in name:
        raise MediaValidationError("ZIP_UNSAFE_PATH", f"ZIP entry {name!r} contains a NUL byte")
    if "\\" in name:
        raise MediaValidationError("ZIP_UNSAFE_PATH", f"ZIP entry {name!r} contains a backslash")
    if name.startswith("/"):
        raise MediaValidationError("ZIP_UNSAFE_PATH", f"ZIP entry {name!r} is an absolute path")
    if len(name) >= 2 and name[1] == ":":
        raise MediaValidationError("ZIP_UNSAFE_PATH", f"ZIP entry {name!r} has a drive prefix")
    trimmed = name.rstrip("/")
    if not trimmed:
        raise MediaValidationError("ZIP_UNSAFE_PATH", f"ZIP entry {name!r} has an unsafe path")
    for part in trimmed.split("/"):
        if part in ("", ".", ".."):
            raise MediaValidationError(
                "ZIP_UNSAFE_PATH", f"ZIP entry {name!r} has an unsafe path component"
            )


def validate_zip_file(path: str | Path) -> None:
    file_path, _ = _checked_file(path, "ZIP")
    try:
        with zipfile.ZipFile(file_path) as archive:
            infos = archive.infolist()
            if len(infos) > MAX_ZIP_ENTRIES:
                raise MediaValidationError(
                    "ZIP_TOO_MANY_ENTRIES",
                    f"ZIP archive has more than {MAX_ZIP_ENTRIES} entries",
                )
            total = 0
            for info in infos:
                _check_zip_entry_name(info.filename)
                if info.flag_bits & 0x1:
                    raise MediaValidationError("ZIP_INVALID", "encrypted ZIP entries are not supported")
                mode = (info.external_attr >> 16) & 0xFFFF
                if stat.S_ISLNK(mode):
                    raise MediaValidationError(
                        "ZIP_SYMLINK", f"ZIP entry {info.filename!r} is a symbolic link"
                    )
                total += max(0, int(info.file_size))
                if total > MAX_ZIP_UNPACKED_BYTES:
                    raise MediaValidationError(
                        "ZIP_TOO_LARGE", "ZIP archive contents exceed 512 MiB unpacked"
                    )
            bad = archive.testzip()
            if bad is not None:
                raise MediaValidationError(
                    "ZIP_CRC_MISMATCH", f"ZIP entry {bad!r} failed its CRC check"
                )
    except MediaValidationError:
        raise
    except zipfile.BadZipFile as exc:
        raise MediaValidationError("ZIP_INVALID", f"not a valid ZIP archive: {exc}") from exc
    except (OSError, EOFError, RuntimeError, NotImplementedError, zlib.error) as exc:
        raise MediaValidationError("ZIP_INVALID", f"ZIP archive could not be read: {exc}") from exc


def validate_json_file(path: str | Path) -> None:
    file_path, size = _checked_file(path, "JSON")
    if size > MAX_JSON_BYTES:
        raise MediaValidationError("JSON_TOO_LARGE", "JSON output is larger than 16 MiB")
    try:
        with file_path.open("r", encoding="utf-8") as file:
            json.load(file)
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError, OSError, RecursionError) as exc:
        raise MediaValidationError("JSON_INVALID", f"output is not valid JSON: {exc}") from exc


def validate_image_file(path: str | Path, kind: str) -> None:
    if kind == "png":
        validate_png_file(path)
    elif kind == "jpeg":
        validate_jpeg_file(path)
    else:
        raise MediaValidationError("INVALID_OUTPUT_KIND", f"unsupported image kind {kind!r}")


def validate_output_file(path: str | Path, output_kind: str) -> None:
    if output_kind == "mp4":
        file_path, _ = _checked_file(path, "MP4")
        try:
            validate_mp4_file(file_path)
        except MP4ValidationError as exc:
            raise MediaValidationError(exc.code, exc.message) from exc
    elif output_kind == "png":
        validate_png_file(path)
    elif output_kind == "jpeg":
        validate_jpeg_file(path)
    elif output_kind == "zip":
        validate_zip_file(path)
    elif output_kind == "json":
        validate_json_file(path)
    else:
        raise MediaValidationError("INVALID_OUTPUT_KIND", f"unsupported output kind {output_kind!r}")
