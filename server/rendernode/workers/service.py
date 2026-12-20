"""Worker pairing, registration, authentication and liveness."""

from __future__ import annotations

import ipaddress
import sqlite3
import uuid

from ..config import Settings
from ..db import Database, json_dumps, now
from ..errors import ApiError
from ..schemas import PairCompleteRequest, WorkerHeartbeatRequest, WorkerRegisterRequest
from ..security import (
    hash_secret,
    is_pair_code,
    new_pair_code,
    new_secret,
    pair_code_digest,
    safe_equal,
    validate_worker_name,
)
from ..serializers import iso, server_info, worker_to_dict


def is_lan_address(host: str | None) -> bool:
    if not host:
        return False
    try:
        address = ipaddress.ip_address(host.strip())
    except ValueError:
        return False
    if address.is_loopback or address.is_private or address.is_link_local:
        return True
    return not address.is_global and not address.is_multicast and not address.is_unspecified


def get_server_id(db: Database) -> str:
    server_id = db.get_meta("server_id")
    if server_id:
        return server_id
    server_id = uuid.uuid4().hex[:16]
    db.set_meta("server_id", server_id)
    return server_id


class PairingService:
    """One-time pairing codes that mint a worker identity and token."""

    def __init__(self, settings: Settings, db: Database) -> None:
        self.settings = settings
        self.db = db

    @property
    def server_id(self) -> str:
        return get_server_id(self.db)

    def create_code(self, ttl_seconds: float | None = None) -> dict:
        ttl = float(ttl_seconds or self.settings.pair_code_ttl_seconds)
        if ttl <= 0 or ttl > 3600:
            raise ApiError(422, "VALIDATION_ERROR", "ttl_seconds must be between 0 and 3600")
        code = new_pair_code()
        salt = new_secret(12)
        timestamp = now()
        with self.db.transaction() as connection:
            connection.execute(
                "DELETE FROM pair_codes WHERE expires_at < ? OR consumed_at IS NOT NULL",
                (timestamp - 3600,),
            )
            connection.execute(
                "INSERT INTO pair_codes(code_hash, salt, created_at, expires_at) VALUES(?, ?, ?, ?)",
                (pair_code_digest(salt, code), salt, timestamp, timestamp + ttl),
            )
        return {
            "code": code,
            "expires_at": iso(timestamp + ttl),
            "expires_in_seconds": ttl,
            "server_id": self.server_id,
            "server_name": self.settings.server_name,
        }

    def _record_attempt(self, ip: str, timestamp: float) -> None:
        with self.db.transaction() as connection:
            connection.execute(
                "INSERT INTO pair_attempts(ip, attempted_at) VALUES (?, ?)", (ip, timestamp)
            )

    def _check_rate(self, ip: str) -> None:
        cutoff = now() - self.settings.pair_rate_window_seconds
        with self.db.transaction() as connection:
            connection.execute("DELETE FROM pair_attempts WHERE attempted_at < ?", (cutoff,))
            row = connection.execute(
                "SELECT COUNT(*) AS total FROM pair_attempts WHERE ip = ? AND attempted_at >= ?",
                (ip, cutoff),
            ).fetchone()
        if row is not None and int(row["total"]) >= self.settings.pair_rate_limit:
            raise ApiError(
                429,
                "PAIR_RATE_LIMITED",
                "too many pairing attempts; wait and try again",
                headers={"Retry-After": str(int(self.settings.pair_rate_window_seconds))},
            )

    def complete(self, req: PairCompleteRequest, client_ip: str | None) -> dict:
        if not is_lan_address(client_ip):
            raise ApiError(
                403, "LAN_ONLY", "pairing is only accepted from the local network"
            )
        if req.protocol_version != self.settings.protocol_version:
            raise ApiError(
                426,
                "PROTOCOL_MISMATCH",
                f"server speaks protocol {self.settings.protocol_version}, "
                f"worker sent {req.protocol_version}",
            )
        ip = client_ip or "unknown"
        self._check_rate(ip)
        if not is_pair_code(req.code):
            self._record_attempt(ip, now())
            raise ApiError(422, "INVALID_PAIR_CODE", "pairing code must be six digits")

        timestamp = now()
        with self.db.read() as connection:
            candidates = connection.execute(
                "SELECT * FROM pair_codes WHERE consumed_at IS NULL AND expires_at > ? "
                "ORDER BY created_at DESC",
                (timestamp,),
            ).fetchall()
        matched = None
        for candidate in candidates:
            if safe_equal(pair_code_digest(candidate["salt"], req.code), candidate["code_hash"]):
                matched = candidate
                break
        if matched is None:
            self._record_attempt(ip, timestamp)
            raise ApiError(409, "INVALID_PAIR_CODE", "pairing code is invalid or has expired")

        worker_name = validate_worker_name(req.worker_name)
        worker_id = uuid.uuid4().hex
        token = new_secret(32)
        token_hash = hash_secret(token)
        with self.db.transaction() as connection:
            claimed = connection.execute(
                "UPDATE pair_codes SET consumed_at = ? WHERE id = ? AND consumed_at IS NULL",
                (timestamp, matched["id"]),
            ).rowcount
            if claimed != 1:
                raise ApiError(409, "INVALID_PAIR_CODE", "pairing code was already used")
            connection.execute(
                """
                INSERT INTO workers(
                    id, name, token_hash, model, os_version, app_version, protocol_version,
                    capabilities_json, status, availability, created_at, registered_at,
                    last_seen_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, '{}', 'pending', 'paused', ?, ?, ?, ?)
                """,
                (
                    worker_id,
                    worker_name,
                    token_hash,
                    req.model[:80],
                    req.os_version[:80],
                    req.app_version[:40],
                    req.protocol_version,
                    timestamp,
                    timestamp,
                    timestamp,
                    timestamp,
                ),
            )
        return {
            "worker_id": worker_id,
            "token": token,
            "server": server_info(self.settings, self.server_id),
        }


class WorkerService:
    def __init__(self, settings: Settings, db: Database) -> None:
        self.settings = settings
        self.db = db

    @property
    def server_id(self) -> str:
        return get_server_id(self.db)

    def authenticate(self, token: str | None) -> sqlite3.Row:
        if not token:
            raise ApiError(
                401, "WORKER_UNAUTHORIZED", "worker token is required",
                headers={"WWW-Authenticate": "Bearer"},
            )
        token_hash = hash_secret(token)
        with self.db.read() as connection:
            row = connection.execute(
                "SELECT * FROM workers WHERE token_hash = ?", (token_hash,)
            ).fetchone()
        if row is None:
            raise ApiError(
                401, "WORKER_UNAUTHORIZED", "worker token is not recognised",
                headers={"WWW-Authenticate": "Bearer"},
            )
        return row

    def get(self, worker_id: str) -> sqlite3.Row | None:
        with self.db.read() as connection:
            return connection.execute(
                "SELECT * FROM workers WHERE id = ?", (worker_id,)
            ).fetchone()

    def register(self, worker: sqlite3.Row, req: WorkerRegisterRequest) -> dict:
        if req.protocol_version != self.settings.protocol_version:
            raise ApiError(
                426,
                "PROTOCOL_MISMATCH",
                f"server speaks protocol {self.settings.protocol_version}, "
                f"worker sent {req.protocol_version}",
            )
        name = validate_worker_name(req.name) if req.name is not None else str(worker["name"])
        timestamp = now()
        capabilities = json_dumps(req.capabilities.model_dump())
        with self.db.transaction() as connection:
            connection.execute(
                """
                UPDATE workers SET
                    name = ?, model = ?, os_version = ?, app_version = ?,
                    protocol_version = ?, capabilities_json = ?, thermal_state = ?,
                    battery_level = ?, is_charging = ?, low_power_mode = ?,
                    availability = ?, status = ?, registered_at = ?, last_seen_at = ?,
                    updated_at = ?
                WHERE id = ?
                """,
                (
                    name,
                    req.model[:80],
                    req.os_version[:80],
                    req.app_version[:40],
                    req.protocol_version,
                    capabilities,
                    req.thermal_state,
                    req.battery_level,
                    None if req.is_charging is None else int(req.is_charging),
                    None if req.low_power_mode is None else int(req.low_power_mode),
                    req.availability,
                    req.availability,
                    timestamp,
                    timestamp,
                    timestamp,
                    worker["id"],
                ),
            )
            row = connection.execute(
                "SELECT * FROM workers WHERE id = ?", (worker["id"],)
            ).fetchone()
        return {
            "worker": worker_to_dict(
                row, now_ts=timestamp, offline_after_seconds=self.settings.offline_after_seconds
            ),
            "server": server_info(self.settings, self.server_id),
        }

    def update_presence(self, worker_id: str, req: WorkerHeartbeatRequest) -> sqlite3.Row:
        timestamp = now()
        assignments: list[str] = ["last_seen_at = ?", "updated_at = ?"]
        values: list[object] = [timestamp, timestamp]
        if req.thermal_state is not None:
            assignments.append("thermal_state = ?")
            values.append(req.thermal_state[:40])
        if req.battery_level is not None:
            assignments.append("battery_level = ?")
            values.append(float(req.battery_level))
        if req.is_charging is not None:
            assignments.append("is_charging = ?")
            values.append(int(req.is_charging))
        if req.low_power_mode is not None:
            assignments.append("low_power_mode = ?")
            values.append(int(req.low_power_mode))
        if req.capabilities is not None:
            assignments.append("capabilities_json = ?")
            values.append(json_dumps(req.capabilities.model_dump()))
        with self.db.transaction() as connection:
            connection.execute(
                f"UPDATE workers SET {', '.join(assignments)} WHERE id = ?",
                (*values, worker_id),
            )
            row = connection.execute(
                "SELECT * FROM workers WHERE id = ?", (worker_id,)
            ).fetchone()
        return row

    def set_availability(self, worker_id: str, availability: str) -> None:
        with self.db.transaction() as connection:
            connection.execute(
                "UPDATE workers SET availability = ?, status = ?, updated_at = ? WHERE id = ?",
                (availability, availability, now(), worker_id),
            )

    def list_workers(self, *, now_ts: float | None = None) -> list[dict]:
        timestamp = now_ts if now_ts is not None else now()
        with self.db.read() as connection:
            rows = connection.execute(
                "SELECT * FROM workers ORDER BY created_at ASC"
            ).fetchall()
        return [
            worker_to_dict(
                row,
                now_ts=timestamp,
                offline_after_seconds=self.settings.offline_after_seconds,
            )
            for row in rows
        ]

    def status_payload(self, *, now_ts: float | None = None) -> dict:
        timestamp = now_ts if now_ts is not None else now()
        workers = self.list_workers(now_ts=timestamp)
        online = [item for item in workers if item["online"]]
        available = [item for item in online if item["availability"] == "idle"]
        return {
            "server": server_info(self.settings, self.server_id),
            "workers": workers,
            "summary": {
                "total": len(workers),
                "online": len(online),
                "available": len(available),
            },
        }
