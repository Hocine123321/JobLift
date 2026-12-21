"""Request authentication helpers for the API layer."""

from __future__ import annotations

import ipaddress
import sqlite3
from dataclasses import dataclass

from fastapi import Request

from ..discovery import lan_ipv4_addresses
from ..errors import ApiError
from ..security import bearer_token, hash_secret, safe_equal


@dataclass
class Caller:
    role: str  # "agent" or "worker"
    worker: sqlite3.Row | None = None
    via: str = "token"


def settings(request: Request):
    return request.app.state.settings


def client_host(request: Request) -> str:
    return request.client.host if request.client else ""


def is_loopback_host(host: str | None) -> bool:
    if not host:
        return False
    try:
        return ipaddress.ip_address(host.strip()).is_loopback
    except ValueError:
        return False


def request_hostname(request: Request) -> str | None:
    """The bare host name from the Host header, without a port."""

    raw = request.headers.get("host")
    if not raw:
        return None
    value = raw.strip().lower()
    if value.startswith("["):
        end = value.find("]")
        if end == -1:
            return None
        return value[1:end] or None
    if value.count(":") == 1:
        hostname = value.partition(":")[0]
        return hostname or None
    return value or None


def is_trusted_loopback_host(request: Request) -> bool:
    """Guard loopback trust against DNS rebinding.

    A loopback caller is trusted without a token only when the Host header is a
    loopback name or one of this machine's LAN addresses, not an arbitrary
    domain that happens to resolve to 127.0.0.1.
    """

    hostname = request_hostname(request)
    if hostname is None:
        return False
    if hostname in {"localhost", "127.0.0.1", "::1"}:
        return True
    try:
        if ipaddress.ip_address(hostname).is_loopback:
            return True
    except ValueError:
        pass
    return hostname in {ip.lower() for ip in lan_ipv4_addresses()}


def lease_token(request: Request) -> str | None:
    value = request.headers.get("x-lease-token")
    if value is None:
        return None
    cleaned = value.strip()
    return cleaned or None


def _agent_from_token(request: Request, token: str | None) -> Caller | None:
    if token is not None and safe_equal(token, request.app.state.settings.api_token):
        return Caller(role="agent", via="token")
    return None


def _worker_from_token(request: Request, token: str | None) -> sqlite3.Row | None:
    if not token:
        return None
    with request.app.state.db.read() as connection:
        return connection.execute(
            "SELECT * FROM workers WHERE token_hash = ?", (hash_secret(token),)
        ).fetchone()


def _unauthorized(message: str) -> ApiError:
    return ApiError(401, "UNAUTHORIZED", message, headers={"WWW-Authenticate": "Bearer"})


def require_agent(request: Request) -> Caller:
    """Agent (PC) access: API token, or no token from a trusted loopback call."""

    token = bearer_token(request.headers.get("authorization"))
    if token is not None:
        caller = _agent_from_token(request, token)
        if caller is not None:
            return caller
        raise _unauthorized("invalid API token")
    if is_loopback_host(client_host(request)):
        if is_trusted_loopback_host(request):
            return Caller(role="agent", via="loopback")
        raise _unauthorized(
            "API token required: loopback trust needs a localhost or LAN Host header"
        )
    raise _unauthorized("API token required for callers outside this machine")


def require_worker(request: Request) -> Caller:
    token = bearer_token(request.headers.get("authorization"))
    row = _worker_from_token(request, token)
    if row is None:
        raise ApiError(
            401,
            "WORKER_UNAUTHORIZED",
            "a valid worker token is required",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return Caller(role="worker", worker=row)


def require_any(request: Request) -> Caller:
    """Either a worker token, the agent API token, or untokened loopback."""

    token = bearer_token(request.headers.get("authorization"))
    if token is not None:
        row = _worker_from_token(request, token)
        if row is not None:
            return Caller(role="worker", worker=row)
        caller = _agent_from_token(request, token)
        if caller is not None:
            return caller
        raise _unauthorized("unrecognised API or worker token")
    if is_loopback_host(client_host(request)):
        if is_trusted_loopback_host(request):
            return Caller(role="agent", via="loopback")
        raise _unauthorized(
            "API token required: loopback trust needs a localhost or LAN Host header"
        )
    raise _unauthorized("API token required for callers outside this machine")


async def read_chunk_body(request: Request, limit: int) -> bytes:
    """Read a raw chunk body without ever buffering more than ``limit`` bytes."""

    length_header = request.headers.get("content-length")
    if length_header is not None:
        try:
            declared = int(length_header)
        except ValueError as exc:
            raise ApiError(400, "INVALID_CONTENT_LENGTH", "Content-Length is not an integer") from exc
        if declared < 0:
            raise ApiError(400, "INVALID_CONTENT_LENGTH", "Content-Length is negative")
        if declared > limit:
            raise ApiError(413, "CHUNK_TOO_LARGE", f"chunk is larger than the server chunk size ({limit} bytes)")
    body = bytearray()
    async for part in request.stream():
        body.extend(part)
        if len(body) > limit:
            raise ApiError(413, "CHUNK_TOO_LARGE", f"chunk is larger than the server chunk size ({limit} bytes)")
    return bytes(body)
