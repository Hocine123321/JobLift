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

SCHEMA_VERSION = 3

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

CREATE TABLE IF NOT EXISTS job_events (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    job_id TEXT NOT NULL,
    event_type TEXT NOT NULL,
    at REAL NOT NULL,
    data_json TEXT NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS idx_job_events_job ON job_events(job_id, id);
"""

JOBS_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    state TEXT NOT NULL CHECK (state IN (
        'queued', 'claimed', 'processing', 'uploading',
        'completed', 'failed', 'canceled'
    )),
    job_type TEXT NOT NULL,
    codec TEXT NOT NULL CHECK (codec IN ('h264', 'hevc', 'copy', 'none')),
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
    spec_json TEXT NOT NULL DEFAULT '{}',
    input_kind TEXT NOT NULL CHECK (input_kind IN ('upload', 'local', 'url')),
    input_upload_id TEXT,
    input_path TEXT,
    input_name TEXT NOT NULL,
    input_size INTEGER NOT NULL,
    input_sha256 TEXT,
    input_mtime_ns INTEGER,
    output_name TEXT NOT NULL,
    output_kind TEXT NOT NULL DEFAULT 'mp4'
        CHECK (output_kind IN ('mp4', 'png', 'jpeg', 'zip', 'json')),
    output_upload_id TEXT,
    output_path TEXT,
    output_size INTEGER,
    output_sha256 TEXT,
    worker_id TEXT,
    lease_token_hash TEXT,
    lease_expires_at REAL,
    served_url TEXT,
    serve_deadline REAL,
    serve_stop_requested INTEGER NOT NULL DEFAULT 0,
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
"""

JOBS_INDEXES = (
    "CREATE INDEX IF NOT EXISTS idx_jobs_queue "
    "ON jobs(state, available_at, priority DESC, created_at ASC)",
    "CREATE INDEX IF NOT EXISTS idx_jobs_worker ON jobs(worker_id, state)",
    "CREATE INDEX IF NOT EXISTS idx_jobs_lease ON jobs(state, lease_expires_at)",
)

JOBS_COLUMNS = (
    "id", "state", "job_type", "codec", "resolution", "fps", "quality",
    "video_bitrate_kbps", "audio_json", "priority", "max_attempts", "attempts",
    "require_hardware", "allow_upscale", "metadata_json", "spec_json",
    "input_kind", "input_upload_id", "input_path", "input_name", "input_size",
    "input_sha256", "input_mtime_ns", "output_name", "output_kind",
    "output_upload_id", "output_path", "output_size", "output_sha256",
    "worker_id", "lease_token_hash", "lease_expires_at", "served_url",
    "serve_deadline", "serve_stop_requested",
    "progress", "stage", "stage_progress", "encoded_seconds", "total_seconds",
    "speed", "eta_seconds", "uploaded_bytes", "output_bytes", "error_code",
    "error_message", "cancel_requested", "queue_released", "retry_of",
    "available_at", "created_at", "queued_at", "started_at", "completed_at",
    "updated_at",
)


def _table_exists(connection: sqlite3.Connection, name: str) -> bool:
    return (
        connection.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", (name,)
        ).fetchone()
        is not None
    )


def _create_jobs_table(connection: sqlite3.Connection) -> None:
    connection.execute(JOBS_TABLE_SQL)
    for statement in JOBS_INDEXES:
        connection.execute(statement)


def _migrate_v1_to_v2(connection: sqlite3.Connection) -> None:
    """Rebuild a schema v1 jobs table with the new web-job columns.

    SQLite cannot relax constraints in place, and the v1 checks rejected the new
    kinds, so the table is copied into the new shape with defaults for the
    columns it did not have.
    """

    connection.execute("ALTER TABLE jobs RENAME TO jobs_v1")
    for index in ("idx_jobs_queue", "idx_jobs_worker", "idx_jobs_lease"):
        connection.execute(f"DROP INDEX IF EXISTS {index}")
    _create_jobs_table(connection)
    columns: list[str] = []
    values: list[str] = []
    for column in JOBS_COLUMNS:
        columns.append(column)
        if column == "spec_json":
            values.append("'{}'")
        elif column == "output_kind":
            values.append("'mp4'")
        elif column == "served_url":
            values.append("NULL")
        elif column == "serve_deadline":
            values.append("NULL")
        elif column == "serve_stop_requested":
            values.append("0")
        else:
            values.append(column)
    connection.execute(
        f"INSERT INTO jobs ({', '.join(columns)}) SELECT {', '.join(values)} FROM jobs_v1"
    )
    connection.execute("DROP TABLE jobs_v1")


def _migrate_v2_to_v3(connection: sqlite3.Connection) -> None:
    """Add serve-lifetime columns to an existing v2 jobs table."""

    columns = {
        row["name"]
        for row in connection.execute("PRAGMA table_info(jobs)").fetchall()
    }
    if "serve_deadline" not in columns:
        connection.execute("ALTER TABLE jobs ADD COLUMN serve_deadline REAL")
    if "serve_stop_requested" not in columns:
        connection.execute(
            "ALTER TABLE jobs ADD COLUMN serve_stop_requested INTEGER NOT NULL DEFAULT 0"
        )


def _migrate(connection: sqlite3.Connection, from_version: int) -> None:
    if from_version < 2:
        _migrate_v1_to_v2(connection)
    if from_version < 3:
        _migrate_v2_to_v3(connection)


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
                connection.execute("BEGIN IMMEDIATE")
                try:
                    if not _table_exists(connection, "jobs"):
                        _create_jobs_table(connection)
                        current = SCHEMA_VERSION
                    else:
                        row = connection.execute(
                            "SELECT value FROM meta WHERE key = 'schema_version'"
                        ).fetchone()
                        try:
                            current = int(row["value"]) if row is not None else 0
                        except (TypeError, ValueError):
                            current = 0
                        if current < SCHEMA_VERSION:
                            _migrate(connection, current)
                    connection.execute(
                        "INSERT INTO meta(key, value) VALUES('schema_version', ?) "
                        "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                        (str(SCHEMA_VERSION),),
                    )
                    connection.execute("COMMIT")
                except BaseException:
                    try:
                        connection.execute("ROLLBACK")
                    except sqlite3.Error:
                        pass
                    raise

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
