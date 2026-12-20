"""Resumable upload sessions backed by files on disk.

Uploads are chunk-indexed, not byte-offset-appended: a client can send chunks in
any order, re-send one after a dropped connection, and ask the server which
index ranges are still missing. Bytes are written to a temporary ``.part`` file
and only atomically moved into their final location after size and SHA-256 have
been verified.
"""

from __future__ import annotations

import os
import sqlite3
import uuid
from pathlib import Path
from typing import Any

from ..config import Settings
from ..db import Database, json_dumps, now
from .files import FileLockRegistry, chunk_count_for, chunk_size_for, missing_ranges


class UploadStore:
    def __init__(self, settings: Settings, db: Database) -> None:
        self.settings = settings
        self.db = db
        self.locks = FileLockRegistry()

    def new_id(self) -> str:
        return uuid.uuid4().hex

    def part_path(self, upload_id: str) -> Path:
        return self.settings.uploads_dir / f"{upload_id}.part"

    def blob_path(self, upload_id: str) -> Path:
        return self.settings.uploads_dir / f"{upload_id}.bin"

    def output_path(self, job_id: str) -> Path:
        return self.settings.outputs_dir / f"{job_id}.mp4"

    def create(
        self,
        connection: sqlite3.Connection,
        *,
        kind: str,
        filename: str,
        expected_size: int,
        expected_sha256: str | None,
        job_id: str | None = None,
        worker_id: str | None = None,
        upload_id: str | None = None,
    ) -> sqlite3.Row:
        upload_id = upload_id or self.new_id()
        chunk_size = self.settings.chunk_size
        chunk_count = chunk_count_for(expected_size, chunk_size)
        timestamp = now()
        connection.execute(
            """
            INSERT INTO uploads(
                id, kind, job_id, worker_id, filename, expected_size,
                chunk_size, chunk_count, expected_sha256, state,
                created_at, updated_at
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, 'uploading', ?, ?)
            """,
            (
                upload_id,
                kind,
                job_id,
                worker_id,
                filename,
                expected_size,
                chunk_size,
                chunk_count,
                expected_sha256,
                timestamp,
                timestamp,
            ),
        )
        path = self.part_path(upload_id)
        with self.locks.lock_for(upload_id):
            with path.open("wb") as file:
                file.truncate(expected_size)
        return self.get(connection, upload_id)

    def get(self, connection: sqlite3.Connection, upload_id: str) -> sqlite3.Row | None:
        return connection.execute("SELECT * FROM uploads WHERE id = ?", (upload_id,)).fetchone()

    def list_for_job(
        self,
        connection: sqlite3.Connection,
        job_id: str,
        *,
        kind: str = "output",
    ) -> list[sqlite3.Row]:
        return list(
            connection.execute(
                "SELECT * FROM uploads WHERE job_id = ? AND kind = ? ORDER BY created_at DESC",
                (job_id, kind),
            ).fetchall()
        )

    def update_state(
        self,
        connection: sqlite3.Connection,
        upload_id: str,
        state: str,
        *,
        actual_sha256: str | None = None,
        completed: bool = False,
    ) -> None:
        timestamp = now()
        connection.execute(
            """
            UPDATE uploads
            SET state = ?, actual_sha256 = COALESCE(?, actual_sha256),
                updated_at = ?, completed_at = CASE WHEN ? THEN ? ELSE completed_at END
            WHERE id = ?
            """,
            (state, actual_sha256, timestamp, 1 if completed else 0, timestamp, upload_id),
        )

    def write_chunk(
        self,
        connection: sqlite3.Connection,
        upload: sqlite3.Row,
        index: int,
        data: bytes,
    ) -> None:
        upload_id = str(upload["id"])
        expected = chunk_size_for(
            int(upload["expected_size"]),
            int(upload["chunk_size"]),
            index,
        )
        if len(data) != expected:
            raise ValueError(f"chunk {index} must be exactly {expected} bytes")
        if len(data) > self.settings.max_upload_bytes:
            raise ValueError("chunk exceeds configured upload byte limit")
        offset = index * int(upload["chunk_size"])
        path = self.part_path(upload_id)
        with self.locks.lock_for(upload_id):
            mode = "r+b" if path.exists() else "w+b"
            with path.open(mode) as file:
                file.truncate(int(upload["expected_size"]))
                file.seek(offset)
                file.write(data)
                file.flush()
                os.fsync(file.fileno())
        connection.execute(
            """
            INSERT INTO upload_chunks(upload_id, idx, size, received_at)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(upload_id, idx) DO UPDATE SET
                size = excluded.size, received_at = excluded.received_at
            """,
            (upload_id, index, len(data), now()),
        )
        connection.execute("UPDATE uploads SET updated_at = ? WHERE id = ?", (now(), upload_id))

    def received_indices(self, connection: sqlite3.Connection, upload_id: str) -> set[int]:
        rows = connection.execute(
            "SELECT idx FROM upload_chunks WHERE upload_id = ?", (upload_id,)
        ).fetchall()
        return {int(row["idx"]) for row in rows}

    def all_chunks_received(self, connection: sqlite3.Connection, upload: sqlite3.Row) -> bool:
        received = self.received_indices(connection, str(upload["id"]))
        return len(received) == int(upload["chunk_count"])

    def status_payload(self, connection: sqlite3.Connection, upload: sqlite3.Row) -> dict[str, Any]:
        upload_id = str(upload["id"])
        received = self.received_indices(connection, upload_id)
        chunk_count = int(upload["chunk_count"])
        chunk_size = int(upload["chunk_size"])
        ranges = missing_ranges(chunk_count, received)
        row = connection.execute(
            "SELECT COALESCE(SUM(size), 0) AS received_bytes FROM upload_chunks WHERE upload_id = ?",
            (upload_id,),
        ).fetchone()
        received_bytes = int(row["received_bytes"]) if row is not None else 0
        missing_chunks = sum(item["end"] - item["start"] + 1 for item in ranges)
        return {
            "upload_id": upload_id,
            "kind": upload["kind"],
            "state": upload["state"],
            "filename": upload["filename"],
            "expected_size": int(upload["expected_size"]),
            "expected_sha256": upload["expected_sha256"],
            "chunk_size": chunk_size,
            "chunk_count": chunk_count,
            "received_chunks": len(received),
            "received_bytes": received_bytes,
            "missing_chunks": missing_chunks,
            "missing_ranges": ranges,
            "complete": upload["state"] == "complete",
        }

    def output_upload_status(
        self, connection: sqlite3.Connection, upload: sqlite3.Row
    ) -> dict[str, Any]:
        payload = self.status_payload(connection, upload)
        payload["job_id"] = upload["job_id"]
        return payload

    def remove_part(self, upload_id: str) -> None:
        try:
            self.part_path(upload_id).unlink(missing_ok=True)
        except OSError:
            pass

    def remove_blob(self, upload_id: str) -> None:
        try:
            self.blob_path(upload_id).unlink(missing_ok=True)
        except OSError:
            pass

    def delete_upload(
        self,
        connection: sqlite3.Connection,
        upload_id: str,
        *,
        remove_files: bool = True,
    ) -> None:
        connection.execute("DELETE FROM uploads WHERE id = ?", (upload_id,))
        if remove_files:
            self.remove_part(upload_id)
            self.remove_blob(upload_id)

    def record_event(
        self,
        connection: sqlite3.Connection,
        job_id: str,
        event_type: str,
        payload: dict[str, Any] | None = None,
    ) -> None:
        connection.execute(
            "INSERT INTO job_events(job_id, event_type, at, data_json) VALUES(?, ?, ?, ?)",
            (job_id, event_type, now(), json_dumps(payload or {})),
        )
