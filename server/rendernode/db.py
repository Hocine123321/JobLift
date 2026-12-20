"""SQLite persistence for the PC server.

The server deliberately uses the standard library SQLite driver: there is no
ORM or external database to install, and a single data directory contains all
state. Every connection enables WAL and foreign keys, and write operations use
``BEGIN IMMEDIATE`` so claiming a job is atomic across requests.
"""

from __future__ import annotations

import json
import sqlite3
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

SCHEMA_VERSION = 1

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS pair_codes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    code_hash TEXT NOT NULL,
    salt TEXT NOT NULL,
    created_at REAL NOT NULL,
    expires_at REAL NOT NULL,
    consumed_at REAL
);

CREATE TABLE IF NOT EXISTS pair_attempts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ip TEXT NOT NULL,
    attempted_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pair_attempts_ip_time
    ON pair_attempts(ip, attempted_at);

CREATE TABLE IF NOT EXISTS workers (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    model TEXT NOT NULL DEFAULT '',
    os_version TEXT NOT NULL DEFAULT '',
    app_version TEXT NOT NULL DEFAULT '',
    protocol_version INTEGER NOT NULL,
    capabilities_json TEXT NOT NULL DEFAULT '{}',
    status TEXT NOT NULL DEFAULT 'idle',
    current_job_id TEXT,
    thermal_state TEXT,
    battery_level REAL,
    is_charging INTEGER,
    low_power_mode INTEGER,
    availability TEXT NOT NULL DEFAULT 'idle',
    created_at REAL NOT NULL,
    registered_at REAL NOT NULL,
    last_seen_at REAL NOT NULL,
    updated_at REAL NOT NULL
);

CREATE TABLE IF NOT EXISTS uploads (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('input', 'output')),
    job_id TEXT,
    worker_id TEXT,
    filename TEXT NOT NULL,
    expected_size INTEGER NOT NULL CHECK (expected_size > 0),
    chunk_size INTEGER NOT NULL CHECK (chunk_size > 0),
    chunk_count INTEGER NOT NULL CHECK (chunk_count > 0),
    expected_sha256 TEXT,
    actual_sha256 TEXT,
    state TEXT NOT NULL DEFAULT 'uploading'
        CHECK (state IN ('uploading', 'complete', 'failed')),
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    completed_at REAL
);
CREATE INDEX IF NOT EXISTS idx_uploads_job ON uploads(job_id, kind, state);

CREATE TABLE IF NOT EXISTS upload_chunks (
    upload_id TEXT NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
    idx INTEGER NOT NULL,
    size INTEGER NOT NULL,
    received_at REAL NOT NULL,
    PRIMARY KEY (upload_id, idx)
);

CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    state TEXT NOT NULL CHECK (state IN (
        'queued', 'claimed', 'processing', 'uploading',
        'completed', 'failed', 'canceled'
    )),
    job_type TEXT NOT NULL,
    codec TEXT NOT NULL CHECK (codec IN ('h264', 'hevc', 'copy')),
    resolution TEXT NOT NULL,
    fps REAL,
    quality TEXT,
    video_bitrate_kbps INTEGER,
    audio_json TEXT NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 2,
    attempts INTEGER NOT NULL DEFAULT 0,
    require_hardware INTEGER NOT NULL DEFAULT 0,
    allow_upscale INTEGER NOT NULL DEFAULT 0,
    metadata_json TEXT NOT NULL DEFAULT '{}',
    input_kind TEXT NOT NULL CHECK (input_kind IN ('upload', 'local')),
    input_upload_id TEXT,
    input_path TEXT,
    input_name TEXT NOT NULL,
    input_size INTEGER NOT NULL,
    input_sha256 TEXT,
    input_mtime_ns INTEGER,
    output_name TEXT NOT NULL,
    output_upload_id TEXT,
    output_path TEXT,
    output_size INTEGER,
    output_sha256 TEXT,
    worker_id TEXT,
    lease_token_hash TEXT,
    lease_expires_at REAL,
    progress REAL NOT NULL DEFAULT 0,
    stage TEXT NOT NULL DEFAULT 'queued',
    stage_progress REAL NOT NULL DEFAULT 0,
    encoded_seconds REAL,
    total_seconds REAL,
    speed REAL,
    eta_seconds REAL,
    uploaded_bytes INTEGER,
    output_bytes INTEGER,
    error_code TEXT,
    error_message TEXT,
    cancel_requested INTEGER NOT NULL DEFAULT 0,
    queue_released INTEGER NOT NULL DEFAULT 0,
    retry_of TEXT,
    available_at REAL NOT NULL,
    created_at REAL NOT NULL,
    queued_at REAL NOT NULL,
    started_at REAL,
    completed_at REAL,
    updated_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_jobs_queue
    ON jobs(state, available_at, priority DESC, created_at ASC);
CREATE INDEX IF NOT EXISTS idx_jobs_worker ON jobs(worker_id, state);
CREATE INDEX IF NOT EXISTS idx_jobs_lease ON jobs(state, lease_expires_at);

CREATE TABLE IF NOT EXISTS job_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id TEXT NOT NULL,
    event_type TEXT NOT NULL,
    at REAL NOT NULL,
    data_json TEXT NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS idx_job_events_job ON job_events(job_id, id);
"""


def now() -> float:
    return time.time()


def json_dumps(value: Any) -> str:
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def json_loads(value: str | None, fallback: Any) -> Any:
    if not value:
        return fallback
    try:
        return json.loads(value)
    except (TypeError, ValueError):
        return fallback


class Database:
    """A small connection factory around one SQLite file."""

    def __init__(self, path: str | Path) -> None:
        self.path = Path(path)
        self._init_lock = threading.RLock()

    def connect(self) -> sqlite3.Connection:
        connection = sqlite3.connect(
            str(self.path),
            timeout=15.0,
            isolation_level=None,
            check_same_thread=False,
        )
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("PRAGMA busy_timeout = 15000")
        connection.execute("PRAGMA journal_mode = WAL")
        connection.execute("PRAGMA synchronous = NORMAL")
        return connection

    @contextmanager
    def read(self) -> Iterator[sqlite3.Connection]:
        connection = self.connect()
        try:
            yield connection
        finally:
            connection.close()

    @contextmanager
    def transaction(self, *, immediate: bool = True) -> Iterator[sqlite3.Connection]:
        """Yield a connection inside one transaction and commit on success."""

        connection = self.connect()
        try:
            connection.execute("BEGIN IMMEDIATE" if immediate else "BEGIN")
            yield connection
            connection.execute("COMMIT")
        except BaseException:
            try:
                connection.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise
        finally:
            connection.close()

    def initialize(self) -> None:
        with self._init_lock:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self.read() as connection:
                connection.executescript(SCHEMA_SQL)
                connection.execute(
                    "INSERT INTO meta(key, value) VALUES('schema_version', ?) "
                    "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (str(SCHEMA_VERSION),),
                )

    def get_meta(self, key: str) -> str | None:
        with self.read() as connection:
            row = connection.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
            return None if row is None else str(row["value"])

    def set_meta(self, key: str, value: str) -> None:
        with self.transaction() as connection:
            connection.execute(
                "INSERT INTO meta(key, value) VALUES(?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (key, value),
            )


def add_event(
    connection: sqlite3.Connection,
    job_id: str,
    event_type: str,
    payload: dict[str, Any] | None = None,
    *,
    at: float | None = None,
) -> None:
    connection.execute(
        "INSERT INTO job_events(job_id, event_type, at, data_json) VALUES(?, ?, ?, ?)",
        (job_id, event_type, at if at is not None else now(), json_dumps(payload or {})),
    )


def row_dict(row: sqlite3.Row | None) -> dict[str, Any] | None:
    return None if row is None else dict(row)
