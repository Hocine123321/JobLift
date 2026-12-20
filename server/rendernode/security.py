"""Small security helpers shared by pairing, auth and uploads."""

from __future__ import annotations

import hashlib
import hmac
import re
import secrets
import unicodedata
from pathlib import Path

from .errors import ApiError

_PAIR_CODE_RE = re.compile(r"^\d{6}$")
_FILE_NAME_RE = re.compile(r"[^A-Za-z0-9._-]+")
_ERROR_CODE_RE = re.compile(r"^[A-Z][A-Z0-9_]{2,63}$")
_NAME_MAX = 80


def hash_secret(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def new_secret(nbytes: int = 32) -> str:
    return secrets.token_urlsafe(nbytes)


def new_pair_code() -> str:
    return f"{secrets.randbelow(1_000_000):06d}"


def is_pair_code(value: str) -> bool:
    return bool(_PAIR_CODE_RE.fullmatch(value))


def pair_code_digest(salt: str, code: str) -> str:
    return hash_secret(f"{salt}:{code}")


def safe_equal(left: str, right: str) -> bool:
    return hmac.compare_digest(left.encode("utf-8"), right.encode("utf-8"))


def bearer_token(header_value: str | None) -> str | None:
    if not header_value:
        return None
    scheme, _, token = header_value.partition(" ")
    if scheme.lower() != "bearer" or not token.strip():
        return None
    return token.strip()


def validate_worker_name(name: str) -> str:
    cleaned = unicodedata.normalize("NFKC", name).strip()
    if not cleaned:
        raise ApiError(422, "VALIDATION_ERROR", "worker_name must not be empty")
    if len(cleaned) > _NAME_MAX:
        raise ApiError(422, "VALIDATION_ERROR", "worker_name is too long")
    if any(ord(char) < 32 or char in "\r\n\t" for char in cleaned):
        raise ApiError(422, "VALIDATION_ERROR", "worker_name contains control characters")
    return cleaned


def validate_error_code(code: str) -> str:
    cleaned = code.strip().upper()
    if not _ERROR_CODE_RE.fullmatch(cleaned):
        raise ApiError(422, "VALIDATION_ERROR", "error code must look like UPPER_SNAKE_CASE")
    return cleaned


def sanitize_filename(name: str, *, fallback: str = "media") -> str:
    """Return a basename safe for headers and logs; never a filesystem path."""

    raw = Path(name.replace("\\", "/")).name
    raw = unicodedata.normalize("NFKC", raw).strip().replace("\x00", "")
    cleaned = _FILE_NAME_RE.sub("_", raw).strip(" .")
    cleaned = re.sub(r"_+", "_", cleaned)
    if not cleaned:
        cleaned = fallback
    return cleaned[:100]


def validate_hex_sha256(value: str | None) -> str | None:
    if value is None:
        return None
    cleaned = value.strip().lower()
    if len(cleaned) != 64 or any(char not in "0123456789abcdef" for char in cleaned):
        raise ApiError(422, "VALIDATION_ERROR", "sha256 must be 64 hexadecimal characters")
    return cleaned


def contained_path(candidate: Path, roots: tuple[Path, ...]) -> Path:
    """Resolve a path and guarantee it stays beneath one of the allowed roots."""

    resolved = candidate.expanduser().resolve(strict=True)
    for root in roots:
        try:
            resolved.relative_to(root.expanduser().resolve(strict=True))
            return resolved
        except (ValueError, FileNotFoundError):
            continue
    raise ApiError(422, "PATH_NOT_ALLOWED", "input file is outside the configured input roots")
