"""Web job kinds: web screenshots, local site serving and live viewing.

Covers the schema v2 migration, per-kind spec validation, capability routing,
ZIP/PNG/JPEG/JSON output validation, served_url reporting and the SDK helpers.
"""

from __future__ import annotations

import io
import sqlite3
import stat
import struct
import threading
import time
import zipfile
import zlib

import httpx
from fastapi.testclient import TestClient

from conftest import AGENT_TOKEN
from helpers import (
    PROTOCOL_VERSION,
    claim,
    heartbeats,
    lease_headers,
    make_mp4,
    pair_worker,
    sha256_bytes,
    upload_input,
)
from rendernode import RenderNodeClient
from rendernode.api.app import create_app
from rendernode.db import Database

PAGE_URL = "https://example.com/map/index.html"


# --------------------------------------------------------------------- builders


def make_png(width: int = 4, height: int = 4) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(kind + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\x00" * (width * 3) for _ in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


def make_jpeg(width: int = 16, height: int = 16) -> bytes:
    sof_payload = struct.pack(">BHHB", 8, height, width, 1) + bytes([1, 0x11, 0])
    sof = b"\xff\xc0" + struct.pack(">H", len(sof_payload) + 2) + sof_payload
    sos_payload = bytes([1, 1, 0, 0, 63, 0])
    sos = b"\xff\xda" + struct.pack(">H", len(sos_payload) + 2) + sos_payload
    return b"\xff\xd8" + sof + sos + b"\x12\x34\x56" + b"\xff\xd9"


def make_zip(entries: dict[str, bytes]) -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
        for name, data in entries.items():
            archive.writestr(name, data)
    return buffer.getvalue()


def make_symlink_zip() -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        info = zipfile.ZipInfo("link")
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        archive.writestr(info, "target")
    return buffer.getvalue()


SITE_ZIP = make_zip({"index.html": b"<html>map</html>", "src/main.js": b"console.log('map')"})
VIEW_ZIP = make_zip({"manifest.json": b'{"shots":["shots/001.png"]}', "shots/001.png": make_png()})
ACCESS_LOG = b'{"requests":[{"method":"GET","path":"/index.html","status":200}]}'


# ---------------------------------------------------------------------- helpers


def _web_worker(
    client,
    *,
    shot: bool = True,
    serve: bool = True,
    view: bool = True,
    name: str = "Web iPhone",
) -> dict:
    worker = pair_worker(client, name)

    def register(flags: dict[str, bool]) -> None:
        response = client.post(
            "/api/workers/register",
            json={
                "name": name,
                "model": "iPhone17,1",
                "os_version": "18.0",
                "app_version": "0.9.0",
                "protocol_version": PROTOCOL_VERSION,
                "capabilities": {
                    "codecs": {
                        "h264": {"encode": True, "hardware_encode": True},
                        "hevc": {"encode": True, "hardware_encode": True},
                    },
                    "supports_mux": True,
                    "supports_shot": flags["shot"],
                    "supports_serve": flags["serve"],
                    "supports_view": flags["view"],
                },
                "availability": "idle",
            },
            headers=worker["headers"],
        )
        assert response.status_code == 200, response.text

    worker["register_flags"] = register
    register({"shot": shot, "serve": serve, "view": view})
    return worker


def _create(client, body: dict):
    return client.post("/api/jobs", json=body)


def _init_output(client, job_id: str, headers: dict, data: bytes, filename: str = "output.bin", *, restart: bool = False) -> dict:
    body = {"filename": filename, "size_bytes": len(data), "sha256": sha256_bytes(data)}
    if restart:
        body["restart"] = True
    init = client.post(f"/api/jobs/{job_id}/output", json=body, headers=headers)
    assert init.status_code == 200, init.text
    return init.json()["upload"]


def _put_output(client, job_id: str, headers: dict, upload: dict, data: bytes) -> None:
    chunk_size = int(upload["chunk_size"])
    for index in range(int(upload["chunk_count"])):
        put = client.put(
            f"/api/jobs/{job_id}/output/{upload['upload_id']}/chunks/{index}",
            content=data[index * chunk_size : (index + 1) * chunk_size],
            headers=headers,
        )
        assert put.status_code == 200, put.text


def _finalize_output(client, job_id: str, headers: dict, upload_id: str):
    return client.post(
        f"/api/jobs/{job_id}/output/{upload_id}/finalize", headers=headers
    )


def _upload_output(client, job_id: str, headers: dict, data: bytes, filename: str = "output.bin"):
    upload = _init_output(client, job_id, headers, data, filename)
    _put_output(client, job_id, headers, upload, data)
    return _finalize_output(client, job_id, headers, upload["upload_id"]), upload


def _started_web_job(client, worker: dict, body: dict):
    created = _create(client, body)
    assert created.status_code == 201, created.text
    job = created.json()
    payload = claim(client, worker)
    assert payload is not None and payload["id"] == job["id"]
    headers = lease_headers(worker, payload)
    ack = client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    assert ack.status_code == 200, ack.text
    return job, payload, headers


def _finalize_named_upload(client, data: bytes, filename: str):
    init = client.post(
        "/api/uploads/inputs",
        json={"filename": filename, "size_bytes": len(data), "sha256": sha256_bytes(data)},
    )
    assert init.status_code == 201, init.text
    upload = init.json()["upload"]
    chunk_size = int(upload["chunk_size"])
    for index in range(int(upload["chunk_count"])):
        chunk = data[index * chunk_size : (index + 1) * chunk_size]
        put = client.put(f"/api/uploads/{upload['upload_id']}/chunks/{index}", content=chunk)
        assert put.status_code == 200, put.text
    return client.post(f"/api/uploads/{upload['upload_id']}/finalize")


# --------------------------------------------------------------- migration


V1_SCHEMA_SQL = """
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE jobs (
    id TEXT PRIMARY KEY,
    state TEXT NOT NULL,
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
CREATE INDEX idx_jobs_queue ON jobs(state, available_at, priority DESC, created_at ASC);
CREATE INDEX idx_jobs_worker ON jobs(worker_id, state);
CREATE INDEX idx_jobs_lease ON jobs(state, lease_expires_at);
INSERT INTO meta(key, value) VALUES('schema_version', '1');
INSERT INTO jobs(
    id, state, job_type, codec, resolution, audio_json, input_kind, input_name,
    input_size, output_name, available_at, created_at, queued_at, updated_at
) VALUES (
    'legacyjob1', 'completed', 'h264', 'h264', '720p', '{"mode":"aac","bitrate_kbps":192,"channels":2}',
    'upload', 'old.mp4', 100, 'old_out.mp4', 1, 1, 1, 1
);
"""


def test_migrates_v1_database_to_v3_preserving_jobs(tmp_path):
    path = tmp_path / "legacy.sqlite3"
    connection = sqlite3.connect(str(path))
    try:
        connection.executescript(V1_SCHEMA_SQL)
        connection.commit()
    finally:
        connection.close()

    db = Database(path)
    db.initialize()
    assert db.get_meta("schema_version") == "3"

    with db.read() as connection:
        row = connection.execute("SELECT * FROM jobs WHERE id = 'legacyjob1'").fetchone()
        assert row is not None
        assert row["output_kind"] == "mp4"
        assert row["spec_json"] == "{}"
        assert row["served_url"] is None
        assert row["input_kind"] == "upload"
        tables = {
            item["name"]
            for item in connection.execute(
                "SELECT name FROM sqlite_master WHERE type = 'table'"
            ).fetchall()
        }
        assert "jobs" in tables and "jobs_v1" not in tables

    # A second start is a no-op and keeps the migrated row.
    db.initialize()
    with db.read() as connection:
        assert connection.execute("SELECT COUNT(*) AS n FROM jobs").fetchone()["n"] == 1


def test_migrates_v1_jobs_table_without_schema_version(tmp_path):
    path = tmp_path / "legacy_no_meta.sqlite3"
    script = V1_SCHEMA_SQL.replace(
        "INSERT INTO meta(key, value) VALUES('schema_version', '1');", ""
    )
    connection = sqlite3.connect(str(path))
    try:
        connection.executescript(script)
        connection.commit()
    finally:
        connection.close()

    db = Database(path)
    db.initialize()
    assert db.get_meta("schema_version") == "3"
    with db.read() as connection:
        row = connection.execute("SELECT * FROM jobs WHERE id = 'legacyjob1'").fetchone()
        assert row["output_kind"] == "mp4" and row["spec_json"] == "{}"
        assert row["serve_deadline"] is None and row["serve_stop_requested"] == 0


def test_migrates_v2_database_to_v3_adding_serve_columns(tmp_path):
    path = tmp_path / "v2.sqlite3"
    db = Database(path)
    db.initialize()
    connection = sqlite3.connect(str(path))
    try:
        connection.execute("ALTER TABLE jobs DROP COLUMN serve_deadline")
        connection.execute("ALTER TABLE jobs DROP COLUMN serve_stop_requested")
        connection.execute("UPDATE meta SET value = '2' WHERE key = 'schema_version'")
        connection.commit()
    finally:
        connection.close()

    db.initialize()
    assert db.get_meta("schema_version") == "3"
    with db.read() as connection:
        columns = {
            row["name"]
            for row in connection.execute("PRAGMA table_info(jobs)").fetchall()
        }
        assert {"serve_deadline", "serve_stop_requested"} <= columns


# ---------------------------------------------------------- creation / validation


def test_web_shot_defaults_are_normalised_and_routed(client):
    worker = _web_worker(client)
    created = _create(
        client,
        {
            "job_type": "web_shot",
            "url": PAGE_URL,
            "spec": {"width": 800, "height": 600, "wait_ms": 2000},
        },
    )
    assert created.status_code == 201, created.text
    job = created.json()
    assert job["job_type"] == "web_shot"
    assert job["codec"] == "none"
    assert job["output_kind"] == "png"
    assert job["output"]["name"] == "example.com.png"
    assert job["input"]["name"] == "example.com/map/index.html"
    assert job["served_url"] is None
    assert job["spec"] == {
        "url": PAGE_URL,
        "width": 800,
        "height": 600,
        "scale": 1,
        "wait_ms": 2000,
        "full_page": False,
        "format": "png",
    }

    payload = claim(client, worker)
    assert payload is not None and payload["id"] == job["id"]
    assert payload["spec"]["url"] == PAGE_URL
    assert payload["output_kind"] == "png"
    assert payload["output"]["container"] == "png"
    headers = lease_headers(worker, payload)
    no_input = client.get(f"/api/jobs/{job['id']}/input", headers=headers)
    assert no_input.status_code == 409
    assert no_input.json()["error"]["code"] == "NO_INPUT"


def test_web_shot_jpeg_and_spec_url(client):
    created = _create(
        client,
        {
            "job_type": "web_shot",
            "spec": {"url": PAGE_URL, "format": "jpeg", "quality": 90, "full_page": True},
        },
    )
    assert created.status_code == 201, created.text
    job = created.json()
    assert job["output_kind"] == "jpeg"
    assert job["output"]["name"] == "example.com.jpg"
    assert job["spec"]["quality"] == 90
    assert job["spec"]["full_page"] is True

    both = _create(
        client,
        {"job_type": "web_shot", "url": PAGE_URL, "spec": {"url": PAGE_URL}},
    )
    assert both.status_code == 201, both.text
    mismatch = _create(
        client,
        {"job_type": "web_shot", "url": "https://example.com/", "spec": {"url": PAGE_URL}},
    )
    assert mismatch.status_code == 422


def test_web_shot_validation_rejects_bad_specs(client):
    cases = [
        ({"job_type": "web_shot", "spec": {}}, "needs a url"),
        ({"job_type": "web_shot", "url": "ftp://example.com"}, "http"),
        ({"job_type": "web_shot", "url": "https://"}, "host"),
        ({"job_type": "web_shot", "url": "https://example.com/a b"}, "whitespace"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"zoom": 2}}, "unknown web_shot spec"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"width": 63}}, "width"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"width": 4097}}, "width"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"height": 32}}, "height"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"scale": 0.5}}, "scale"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"scale": 4}}, "scale"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"scale": True}}, "scale"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"wait_ms": 30001}}, "wait_ms"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"full_page": "yes"}}, "full_page"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"format": "webp"}}, "format"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"format": "png", "quality": 80}}, "quality"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"format": "jpeg", "quality": 0}}, "quality"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"width": 4096, "scale": 3}}, "8192"),
        ({"job_type": "web_shot", "url": PAGE_URL, "spec": {"width": 4096, "height": 4096, "scale": 2}}, "megapixels"),
        ({"job_type": "web_shot", "url": PAGE_URL, "input_upload_id": "abc12345"}, "web_shot"),
    ]
    for body, expected in cases:
        response = _create(client, body)
        assert response.status_code == 422, (body, response.text)
        message = response.json()["error"]["message"] + " " + str(response.json()["error"].get("details"))
        assert expected in message, (body, message)


def test_view_and_serve_validation(client):
    no_url = _create(client, {"job_type": "view"})
    assert no_url.status_code == 422
    bad_spec = _create(client, {"job_type": "view", "url": PAGE_URL, "spec": {"width": 100}})
    assert bad_spec.status_code == 422
    assert bad_spec.json()["error"]["code"] == "VALIDATION_ERROR"

    view = _create(client, {"job_type": "view", "url": PAGE_URL})
    assert view.status_code == 201, view.text
    body = view.json()
    assert body["output_kind"] == "zip"
    assert body["output"]["name"] == "example.com.zip"
    assert body["spec"] == {"url": PAGE_URL}
    assert body["codec"] == "none"

    mp4_upload = upload_input(client, make_mp4(duration=1.0, filler=b"not-a-zip"))
    not_zip = _create(
        client, {"job_type": "serve", "input_upload_id": mp4_upload["upload_id"]}
    )
    assert not_zip.status_code == 422
    assert not_zip.json()["error"]["code"] == "INVALID_INPUT"

    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    serve = _create(
        client, {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]}
    )
    assert serve.status_code == 201, serve.text
    job = serve.json()
    assert job["output_kind"] == "json"
    assert job["output"]["name"] == "site-access.json"
    assert job["spec"] == {"serve_seconds": 600, "port": 0, "index": "index.html"}
    assert job["input"]["name"] == "site.zip"

    custom = _create(
        client,
        {
            "job_type": "serve",
            "input_upload_id": zip_upload["upload_id"],
            "spec": {"serve_seconds": 120, "port": 8080, "index": "app/index.html"},
            "output_name": "access",
        },
    )
    assert custom.status_code == 201, custom.text
    assert custom.json()["spec"]["serve_seconds"] == 120
    assert custom.json()["spec"]["port"] == 8080
    assert custom.json()["output"]["name"] == "access.json"

    with_token = _create(
        client,
        {
            "job_type": "serve",
            "input_upload_id": zip_upload["upload_id"],
            "spec": {"token": "map-token_1234"},
        },
    )
    assert with_token.status_code == 201, with_token.text
    assert with_token.json()["spec"]["token"] == "map-token_1234"

    bad_serve_specs = [
        {"serve_seconds": 5},
        {"serve_seconds": 3601},
        {"serve_seconds": "600"},
        {"serve_seconds": 10**400},
        {"port": 80},
        {"port": 70000},
        {"port": True},
        {"index": "../index.html"},
        {"index": "/index.html"},
        {"index": "a\\b"},
        {"index": "a//b"},
        {"index": ""},
        {"token": "short"},
        {"token": "has space in it"},
        {"token": 12345678},
        {"extra": 1},
    ]
    for spec in bad_serve_specs:
        response = _create(
            client,
            {"job_type": "serve", "input_upload_id": zip_upload["upload_id"], "spec": spec},
        )
        assert response.status_code == 422, (spec, response.text)

    bad_serve_body = [
        {"job_type": "serve"},
        {"job_type": "serve", "input_upload_id": zip_upload["upload_id"], "input_path": "/tmp/site.zip"},
        {"job_type": "serve", "input_upload_id": zip_upload["upload_id"], "url": PAGE_URL},
    ]
    for body in bad_serve_body:
        response = _create(client, body)
        assert response.status_code == 422, (body, response.text)


# ----------------------------------------------------------- input zip validation


def test_zip_input_finalize_validation(client):
    garbage = _finalize_named_upload(client, b"not a zip archive at all", "site.zip")
    assert garbage.status_code == 422
    assert garbage.json()["error"]["code"] == "ZIP_INVALID"

    mp4_named_zip = _finalize_named_upload(client, make_mp4(), "site.zip")
    assert mp4_named_zip.status_code == 422
    assert mp4_named_zip.json()["error"]["code"] == "ZIP_INVALID"

    traversal = _finalize_named_upload(
        client, make_zip({"index.html": b"hi", "../escape.txt": b"oops"}), "site.zip"
    )
    assert traversal.status_code == 422
    assert traversal.json()["error"]["code"] == "ZIP_UNSAFE_PATH"

    absolute = _finalize_named_upload(client, make_zip({"/etc/passwd": b"x"}), "site.zip")
    assert absolute.status_code == 422
    assert absolute.json()["error"]["code"] == "ZIP_UNSAFE_PATH"

    symlink = _finalize_named_upload(client, make_symlink_zip(), "site.zip")
    assert symlink.status_code == 422
    assert symlink.json()["error"]["code"] == "ZIP_SYMLINK"

    good = _finalize_named_upload(client, SITE_ZIP, "site.zip")
    assert good.status_code == 200, good.text
    assert good.json()["upload"]["complete"] is True


# ------------------------------------------------------------------- routing


def test_capability_routing_for_web_jobs(client):
    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    shot_worker = _web_worker(client, shot=True, serve=False, view=False, name="Shot Only")
    serve_worker = _web_worker(client, shot=False, serve=True, view=False, name="Serve Only")
    view_worker = _web_worker(client, shot=False, serve=False, view=True, name="View Only")
    plain_worker = _web_worker(client, shot=False, serve=False, view=False, name="Video Only")
    shot_job = _create(client, {"job_type": "web_shot", "url": PAGE_URL}).json()
    view_job = _create(client, {"job_type": "view", "url": PAGE_URL}).json()
    serve_job = _create(
        client, {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]}
    ).json()

    # A worker without web capabilities gets none of the web jobs.
    assert claim(client, plain_worker) is None
    # Each web worker claims only the kind it advertised.
    assert claim(client, shot_worker)["id"] == shot_job["id"]
    assert claim(client, serve_worker)["id"] == serve_job["id"]
    assert claim(client, view_worker)["id"] == view_job["id"]


# ------------------------------------------------------------------- diagnostics


def test_queued_web_jobs_explain_what_they_wait_for(client):
    job = _create(client, {"job_type": "web_shot", "url": PAGE_URL}).json()
    view = client.get(f"/api/jobs/{job['id']}").json()
    assert view["queue_reason"] == "waiting_for_capability"
    assert view["waiting_for_capability"] == "supports_shot"
    listed = client.get("/api/jobs").json()["jobs"]
    assert any(
        item["id"] == job["id"]
        and item["queue_reason"] == "waiting_for_capability"
        and item["waiting_for_capability"] == "supports_shot"
        for item in listed
    )

    worker = _web_worker(client, shot=True, serve=False, view=False)
    view = client.get(f"/api/jobs/{job['id']}").json()
    assert view["queue_reason"] is None
    assert view["waiting_for_capability"] == "supports_shot"

    heartbeats(client, worker, availability="paused")
    view = client.get(f"/api/jobs/{job['id']}").json()
    assert view["queue_reason"] == "workers_paused"
    heartbeats(client, worker, availability="idle")
    view = client.get(f"/api/jobs/{job['id']}").json()
    assert view["queue_reason"] is None


def test_queued_web_job_reports_worker_offline(settings_factory):
    settings = settings_factory(offline_after_seconds=0.1, sweeper_interval_seconds=5.0)
    app = create_app(settings)
    with TestClient(
        app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)
    ) as fast:
        job = _create(fast, {"job_type": "web_shot", "url": PAGE_URL}).json()
        worker = _web_worker(fast, shot=True, serve=False, view=False)
        time.sleep(0.2)
        view = fast.get(f"/api/jobs/{job['id']}").json()
        assert view["queue_reason"] == "waiting_for_worker_online"
        assert view["waiting_for_capability"] == "supports_shot"
        heartbeats(fast, worker, availability="idle")
        view = fast.get(f"/api/jobs/{job['id']}").json()
        assert view["queue_reason"] is None


def test_failed_job_keeps_worker_and_exposes_errors_and_events(client):
    worker = _web_worker(client, shot=True, serve=False, view=False)
    job, _, headers = _started_web_job(
        client, worker, {"job_type": "web_shot", "url": PAGE_URL}
    )
    job_id = job["id"]
    message = "Web screenshots need JobLift in the foreground."
    failed = client.post(
        f"/api/jobs/{job_id}/fail",
        json={"code": "APP_BACKGROUNDED", "message": message, "retryable": False},
        headers=headers,
    )
    assert failed.status_code == 200, failed.text
    body = failed.json()
    assert body["state"] == "failed"
    assert body["worker_id"] == worker["worker_id"]
    assert body["error"] == {"code": "APP_BACKGROUNDED", "message": message}
    assert body["error_code"] == "APP_BACKGROUNDED"
    assert body["error_message"] == message

    listed = client.get("/api/jobs", params={"state": "failed"}).json()["jobs"]
    assert any(item["id"] == job_id and item["worker_id"] == worker["worker_id"] for item in listed)
    events = client.get(f"/api/jobs/{job_id}/events").json()["events"]
    assert [event["event_type"] for event in events] == [
        "created",
        "claimed",
        "acknowledged",
        "failed",
    ]
    assert events[-1]["data"] == {"code": "APP_BACKGROUNDED", "message": message}
    assert events[-1]["at"].endswith("Z")


def test_web_shot_actions_headers_and_cookies_validation(client):
    created = _create(
        client,
        {
            "job_type": "web_shot",
            "url": PAGE_URL,
            "spec": {
                "wait_ms": 10,
                "actions": [
                    {"type": "wait", "ms": 100},
                    {"type": "wait_for_selector", "selector": "#app"},
                    {"type": "click", "selector": "button.go"},
                    {"type": "type", "selector": "input[name=q]", "text": "map"},
                    {"type": "scroll", "y": 200},
                    {"type": "eval", "script": "document.title"},
                ],
                "headers": {"Authorization": "Bearer token", "X-Map": "city"},
                "cookies": [
                    {
                        "name": "session",
                        "value": "abc",
                        "domain": ".example.com",
                        "path": "/",
                        "secure": True,
                    }
                ],
                "capture_console": True,
                "capture_network": True,
            },
        },
    )
    assert created.status_code == 201, created.text
    spec = created.json()["spec"]
    assert [step["type"] for step in spec["actions"]] == [
        "wait",
        "wait_for_selector",
        "click",
        "type",
        "scroll",
        "eval",
    ]
    assert spec["actions"][1]["timeout_ms"] == 5000
    assert spec["actions"][4] == {"type": "scroll", "x": 0, "y": 200}
    assert spec["headers"] == {"Authorization": "Bearer token", "X-Map": "city"}
    assert spec["cookies"] == [
        {
            "name": "session",
            "value": "abc",
            "domain": "example.com",
            "path": "/",
            "secure": True,
        }
    ]
    assert spec["capture_console"] is True
    assert spec["capture_network"] is True

    null_domain = _create(
        client,
        {
            "job_type": "web_shot",
            "url": PAGE_URL,
            "spec": {
                "cookies": [{"name": "session", "value": "abc", "domain": None}],
            },
        },
    )
    assert null_domain.status_code == 201, null_domain.text
    assert "domain" not in null_domain.json()["spec"]["cookies"][0]

    bad_specs = [
        {"actions": "click"},
        {"actions": [{"type": "tap"}]},
        {"actions": [{"type": "click", "selector": ""}]},
        {"actions": [{"type": "wait", "ms": -1}]},
        {"actions": [{"type": "wait", "ms": 60_001}]},
        {"actions": [{"type": "click", "selector": "#a", "extra": 1}]},
        {"actions": [{"type": "type", "selector": "#a", "text": 5}]},
        {"actions": [{"type": "scroll", "x": -1}]},
        {"actions": [{"type": "eval", "script": "  "}]},
        {"actions": [{"type": "wait_for_selector", "selector": "#a", "timeout_ms": 30_001}]},
        {"actions": [{"type": "wait", "ms": 1}] * 51},
        {"headers": {"Host": "evil.example"}},
        {"headers": {"Bad Header": "x"}},
        {"headers": {"X-A": "line\nbreak"}},
        {"cookies": [{"name": "bad name", "value": "x"}]},
        {"cookies": [{"name": "a", "value": "x", "path": "relative"}]},
        {"cookies": [{"name": "a", "value": "x", "path": None}]},
        {"cookies": [{"name": "a", "value": "x", "domain": "."}]},
        {"cookies": [{"name": "a", "value": "x", "domain": "bad/host"}]},
        {"cookies": [{"name": "a", "value": "x", "domain": "bad host"}]},
        {"cookies": [{"name": "a", "value": "x", "domain": 5}]},
        {"cookies": [{"name": "a", "value": "x", "extra": True}]},
        {"capture_console": "yes"},
        {"capture_network": 1},
        {"scale": 10**400},
    ]
    for spec_value in bad_specs:
        response = _create(
            client, {"job_type": "web_shot", "url": PAGE_URL, "spec": spec_value}
        )
        assert response.status_code == 422, (spec_value, response.text)


def test_serve_job_extend_stop_and_diagnostics(client):
    worker = _web_worker(client, shot=False, serve=True, view=False)
    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    created = _create(
        client, {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]}
    )
    assert created.status_code == 201, created.text
    job = created.json()
    job_id = job["id"]
    assert job["serve_deadline"] is None
    assert job["serve_stop_requested"] is False
    payload = claim(client, worker)
    assert payload is not None and payload["id"] == job_id
    headers = lease_headers(worker, payload)
    ack = client.post(f"/api/jobs/{job_id}/ack", headers=headers)
    assert ack.status_code == 200

    early_extend = client.post(f"/api/jobs/{job_id}/serve/extend", json={"seconds": 60})
    assert early_extend.status_code == 409
    assert early_extend.json()["error"]["code"] == "NOT_SERVING"
    early_stop = client.post(f"/api/jobs/{job_id}/serve/stop")
    assert early_stop.status_code == 409

    served = "http://192.168.1.50:8080/"
    diagnostics = {"console": [{"level": "error", "message": "boom"}]}
    progress = client.post(
        f"/api/jobs/{job_id}/progress",
        json={
            "progress": 0.2,
            "stage": "serving",
            "stage_progress": 0.2,
            "served_url": served,
            "diagnostics": diagnostics,
        },
        headers=headers,
    )
    assert progress.status_code == 200, progress.text
    body = progress.json()
    assert body["serve_deadline"] is not None
    assert body["serve_stop_requested"] is False
    deadline1 = client.get(f"/api/jobs/{job_id}").json()["serve_deadline"]

    other_worker = _web_worker(
        client, shot=False, serve=True, view=False, name="Other iPhone"
    )
    forbidden_extend = client.post(
        f"/api/jobs/{job_id}/serve/extend",
        json={"seconds": 60},
        headers=other_worker["headers"],
    )
    assert forbidden_extend.status_code == 403
    forbidden_stop = client.post(
        f"/api/jobs/{job_id}/serve/stop", headers=other_worker["headers"]
    )
    assert forbidden_stop.status_code == 403

    owner_extend = client.post(
        f"/api/jobs/{job_id}/serve/extend",
        json={"seconds": 60},
        headers=worker["headers"],
    )
    assert owner_extend.status_code == 200, owner_extend.text

    extended = client.post(f"/api/jobs/{job_id}/serve/extend", json={"seconds": 120})
    assert extended.status_code == 200, extended.text
    deadline2 = extended.json()["serve_deadline"]
    assert deadline2 != deadline1
    stopped = client.post(f"/api/jobs/{job_id}/serve/stop")
    assert stopped.status_code == 200, stopped.text
    assert stopped.json()["serve_stop_requested"] is True
    stopped_again = client.post(f"/api/jobs/{job_id}/serve/stop")
    assert stopped_again.status_code == 200, stopped_again.text
    follow_up = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.4, "stage": "serving", "stage_progress": 0.4},
        headers=headers,
    )
    assert follow_up.status_code == 200
    assert follow_up.json()["serve_stop_requested"] is True

    events = client.get(f"/api/jobs/{job_id}/events").json()["events"]
    kinds = [event["event_type"] for event in events]
    assert kinds.count("serve_stop_requested") == 1
    assert "serve_extended" in kinds and "serve_stop_requested" in kinds
    assert any(
        event["event_type"] == "diagnostics" and event["data"] == diagnostics
        for event in events
    )

    verifying = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.9, "stage": "verifying", "stage_progress": 0.5},
        headers=headers,
    )
    assert verifying.status_code == 200
    not_serving_extend = client.post(
        f"/api/jobs/{job_id}/serve/extend", json={"seconds": 60}
    )
    assert not_serving_extend.status_code == 409
    assert not_serving_extend.json()["error"]["code"] == "NOT_SERVING"
    not_serving_stop = client.post(f"/api/jobs/{job_id}/serve/stop")
    assert not_serving_stop.status_code == 409
    assert not_serving_stop.json()["error"]["code"] == "NOT_SERVING"

    view_job = _create(client, {"job_type": "view", "url": PAGE_URL}).json()
    assert (
        client.post(
            f"/api/jobs/{view_job['id']}/serve/extend", json={"seconds": 60}
        ).status_code
        == 422
    )
    assert client.post(f"/api/jobs/{view_job['id']}/serve/stop").status_code == 422


# ---------------------------------------------------------------- web_shot run


def test_web_shot_png_output_is_validated_and_delivered(client):
    worker = _web_worker(client, shot=True, serve=False, view=False)
    job, payload, headers = _started_web_job(
        client, worker, {"job_type": "web_shot", "url": PAGE_URL}
    )
    job_id = job["id"]

    loading = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.1, "stage": "loading", "stage_progress": 0.5},
        headers=headers,
    )
    assert loading.status_code == 200, loading.text
    capturing = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.6, "stage": "capturing", "stage_progress": 0.5},
        headers=headers,
    )
    assert capturing.status_code == 200, capturing.text
    assert client.get(f"/api/jobs/{job_id}").json()["stage"] == "capturing"

    # A non-PNG upload is rejected at finalize and stays restartable.
    garbage = b"<html>not a png</html>"
    bad_upload = _init_output(client, job_id, headers, garbage, "example.com.png")
    _put_output(client, job_id, headers, bad_upload, garbage)
    rejected = _finalize_output(client, job_id, headers, bad_upload["upload_id"])
    assert rejected.status_code == 422, rejected.text
    error = rejected.json()["error"]
    assert error["code"] == "PNG_INVALID"
    assert error["message"].startswith("output failed PNG validation:")
    assert client.get(f"/api/jobs/{job_id}").json()["state"] == "uploading"

    png = make_png(8, 6)
    finalize, upload = _upload_output(client, job_id, headers, png, "example.com.png")
    assert finalize.status_code == 200, finalize.text
    complete = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": upload["upload_id"]},
        headers=headers,
    )
    assert complete.status_code == 200, complete.text
    done = complete.json()
    assert done["state"] == "completed"
    assert done["output_kind"] == "png"
    assert done["output"]["name"] == "example.com.png"
    assert done["output"]["available"] is True

    downloaded = client.get(f"/api/jobs/{job_id}/output")
    assert downloaded.status_code == 200
    assert downloaded.headers["content-type"] == "image/png"
    assert "example.com.png" in downloaded.headers["content-disposition"]
    assert downloaded.content == png


def test_web_shot_jpeg_output_is_delivered(client):
    worker = _web_worker(client, shot=True, serve=False, view=False)
    job, _, headers = _started_web_job(
        client,
        worker,
        {"job_type": "web_shot", "url": PAGE_URL, "spec": {"format": "jpeg", "quality": 80}},
    )
    job_id = job["id"]
    assert job["output"]["name"] == "example.com.jpg"
    jpeg = make_jpeg()
    finalize, upload = _upload_output(client, job_id, headers, jpeg, "example.com.jpg")
    assert finalize.status_code == 200, finalize.text
    complete = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": upload["upload_id"]},
        headers=headers,
    )
    assert complete.status_code == 200, complete.text
    assert complete.json()["output_kind"] == "jpeg"
    downloaded = client.get(f"/api/jobs/{job_id}/output")
    assert downloaded.status_code == 200
    assert downloaded.headers["content-type"] == "image/jpeg"
    assert downloaded.content == jpeg


# ------------------------------------------------------------------- serve run


def test_serve_job_reports_served_url_and_validates_json(client, settings):
    worker = _web_worker(client, shot=True, serve=True, view=False)
    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    job, _, headers = _started_web_job(
        client,
        worker,
        {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]},
    )
    job_id = job["id"]

    # Completing before reporting the served URL is rejected cleanly.
    early = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": zip_upload["upload_id"]},
        headers=headers,
    )
    assert early.status_code == 422
    assert early.json()["error"]["code"] == "SERVED_URL_REQUIRED"

    invalid_url = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.4, "stage": "serving", "stage_progress": 0.5, "served_url": "ftp://192.168.1.50"},
        headers=headers,
    )
    assert invalid_url.status_code == 422

    served_url = "http://192.168.1.50:8080/"
    progress = client.post(
        f"/api/jobs/{job_id}/progress",
        json={
            "progress": 0.4,
            "stage": "serving",
            "stage_progress": 0.5,
            "served_url": served_url,
        },
        headers=headers,
    )
    assert progress.status_code == 200, progress.text
    current = client.get(f"/api/jobs/{job_id}").json()
    assert current["served_url"] == served_url
    assert current["state"] == "processing"

    with sqlite3.connect(str(settings.db_path)) as connection:
        events = connection.execute(
            "SELECT event_type, data_json FROM job_events WHERE job_id = ? ORDER BY id",
            (job_id,),
        ).fetchall()
    assert any(kind == "served_url" and served_url in data for kind, data in events)

    # A non-JSON access log is rejected.
    bad = b"not json at all"
    bad_upload = _init_output(client, job_id, headers, bad, "site-access.json")
    _put_output(client, job_id, headers, bad_upload, bad)
    rejected = _finalize_output(client, job_id, headers, bad_upload["upload_id"])
    assert rejected.status_code == 422
    assert rejected.json()["error"]["code"] == "JSON_INVALID"
    assert rejected.json()["error"]["message"].startswith("output failed JSON validation:")

    finalize, upload = _upload_output(client, job_id, headers, ACCESS_LOG, "site-access.json")
    assert finalize.status_code == 200, finalize.text
    complete = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": upload["upload_id"]},
        headers=headers,
    )
    assert complete.status_code == 200, complete.text
    done = complete.json()
    assert done["state"] == "completed"
    assert done["output_kind"] == "json"
    assert done["served_url"] == served_url

    downloaded = client.get(f"/api/jobs/{job_id}/output")
    assert downloaded.status_code == 200
    assert downloaded.headers["content-type"] == "application/json"
    assert downloaded.content == ACCESS_LOG

    # served_url is rejected for jobs that are not serve jobs.
    worker["register_flags"]({"shot": True, "serve": True, "view": False})
    shot, _, shot_headers = _started_web_job(
        client, worker, {"job_type": "web_shot", "url": PAGE_URL}
    )
    wrong = client.post(
        f"/api/jobs/{shot['id']}/progress",
        json={
            "progress": 0.5,
            "stage": "capturing",
            "stage_progress": 0.5,
            "served_url": served_url,
        },
        headers=shot_headers,
    )
    assert wrong.status_code == 422
    assert wrong.json()["error"]["code"] == "INVALID_JOB"


def test_requeued_serve_job_clears_served_url(client):
    worker = _web_worker(client, shot=False, serve=True, view=False)
    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    job, payload, headers = _started_web_job(
        client,
        worker,
        {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]},
    )
    job_id = job["id"]
    served_url = "http://192.168.1.50:8080/"
    progress = client.post(
        f"/api/jobs/{job_id}/progress",
        json={
            "progress": 0.2,
            "stage": "serving",
            "stage_progress": 0.2,
            "served_url": served_url,
        },
        headers=headers,
    )
    assert progress.status_code == 200
    released = client.post(
        f"/api/jobs/{job_id}/release",
        json={"reason": "worker asked to stop"},
        headers=headers,
    )
    assert released.status_code == 200, released.text
    requeued = released.json()
    assert requeued["state"] == "queued"
    assert requeued["served_url"] is None


# -------------------------------------------------------------------- view run


def test_view_job_uploads_screenshots_zip(client):
    worker = _web_worker(client, shot=False, serve=False, view=True)
    job, payload, headers = _started_web_job(
        client, worker, {"job_type": "view", "url": PAGE_URL}
    )
    job_id = job["id"]
    assert payload["spec"] == {"url": PAGE_URL}
    assert payload["output_kind"] == "zip"

    progress = client.post(
        f"/api/jobs/{job_id}/progress",
        json={"progress": 0.5, "stage": "viewing", "stage_progress": 0.5},
        headers=headers,
    )
    assert progress.status_code == 200, progress.text
    assert client.get(f"/api/jobs/{job_id}").json()["stage"] == "viewing"

    finalize, upload = _upload_output(client, job_id, headers, VIEW_ZIP, "example.com.zip")
    assert finalize.status_code == 200, finalize.text
    complete = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": upload["upload_id"]},
        headers=headers,
    )
    assert complete.status_code == 200, complete.text
    done = complete.json()
    assert done["state"] == "completed"
    assert done["output_kind"] == "zip"
    assert done["output"]["name"] == "example.com.zip"

    downloaded = client.get(f"/api/jobs/{job_id}/output")
    assert downloaded.status_code == 200
    assert downloaded.headers["content-type"] == "application/zip"
    assert downloaded.content == VIEW_ZIP

    # Unsafe ZIPs and non-ZIP bytes are rejected as view outputs too.
    for bad, code in [
        (make_zip({"index.html": b"x", "../escape.txt": b"y"}), "ZIP_UNSAFE_PATH"),
        (b"not a zip file", "ZIP_INVALID"),
        (make_symlink_zip(), "ZIP_SYMLINK"),
    ]:
        other, _, other_headers = _started_web_job(
            client, worker, {"job_type": "view", "url": "https://example.com/b"}
        )
        rejected, _ = _upload_output(
            client, other["id"], other_headers, bad, other["output"]["name"]
        )
        assert rejected.status_code == 422, (code, rejected.text)
        assert rejected.json()["error"]["code"] == code
        assert rejected.json()["error"]["message"].startswith("output failed ZIP validation:")
        assert client.get(f"/api/jobs/{other['id']}").json()["state"] == "uploading"
        canceled = client.post(f"/api/jobs/{other['id']}/cancel", headers=worker["headers"])
        assert canceled.status_code == 200


# ------------------------------------------------------------------- retries


def test_retry_copies_web_spec_and_url_input(client):
    view = _create(client, {"job_type": "view", "url": PAGE_URL}).json()
    canceled = client.post(f"/api/jobs/{view['id']}/cancel")
    assert canceled.status_code == 200
    assert canceled.json()["state"] == "canceled"
    retried = client.post(f"/api/jobs/{view['id']}/retry")
    assert retried.status_code == 201, retried.text
    copy = retried.json()
    assert copy["retry_of"] == view["id"]
    assert copy["job_type"] == "view"
    assert copy["spec"] == {"url": PAGE_URL}
    assert copy["output_kind"] == "zip"
    assert copy["output"]["name"] == "example.com.zip"
    assert copy["input"]["name"] == view["input"]["name"]
    assert copy["input"]["upload_id"] is None

    zip_upload = upload_input(client, SITE_ZIP, filename="site.zip")
    serve = _create(
        client, {"job_type": "serve", "input_upload_id": zip_upload["upload_id"]}
    ).json()
    client.post(f"/api/jobs/{serve['id']}/cancel")
    copy = client.post(f"/api/jobs/{serve['id']}/retry").json()
    assert copy["retry_of"] == serve["id"]
    assert copy["job_type"] == "serve"
    assert copy["spec"] == {"serve_seconds": 600, "port": 0, "index": "index.html"}
    assert copy["output_kind"] == "json"
    assert copy["input"]["upload_id"] == zip_upload["upload_id"]
    assert copy["output"]["name"] == "site-access.json"


# ----------------------------------------------------------------------- SDK


def _pair_http(url: str, name: str) -> dict:
    with httpx.Client(base_url=url, timeout=10.0) as http:
        code = http.post("/api/pair/codes", json={}).json()["code"]
        paired = http.post(
            "/api/pair/complete",
            json={
                "code": code,
                "worker_name": name,
                "model": "iPhone17,1",
                "os_version": "18.0",
                "app_version": "0.9.0",
                "protocol_version": PROTOCOL_VERSION,
            },
        )
        paired.raise_for_status()
        payload = paired.json()
        return {"worker_id": payload["worker_id"], "token": payload["token"]}


class ServeHttpFakeWorker:
    """Runs a serve job over real HTTP: report served_url, upload access JSON."""

    def __init__(self, base_url: str, worker: dict, *, served_url: str, output: bytes) -> None:
        self.base_url = base_url.rstrip("/")
        self.headers = {"Authorization": f"Bearer {worker['token']}"}
        self.served_url = served_url
        self.output = output
        self.stop = False
        self.thread: threading.Thread | None = None

    def start(self) -> "ServeHttpFakeWorker":
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        return self

    def join(self, timeout: float = 10.0) -> None:
        if self.thread is not None:
            self.thread.join(timeout)

    def _run(self) -> None:
        with httpx.Client(base_url=self.base_url, timeout=30.0) as http:
            reg = http.post(
                "/api/workers/register",
                json={
                    "name": "HTTP Serve iPhone",
                    "model": "iPhone17,1",
                    "os_version": "18.0",
                    "app_version": "0.9.0",
                    "protocol_version": PROTOCOL_VERSION,
                    "capabilities": {
                        "codecs": {"h264": {"encode": True, "hardware_encode": True}},
                        "supports_serve": True,
                    },
                    "availability": "idle",
                },
                headers=self.headers,
            )
            reg.raise_for_status()
            while not self.stop:
                response = http.post(
                    "/api/jobs/next", json={"wait_seconds": 0.3}, headers=self.headers
                )
                if response.status_code == 204:
                    continue
                if response.status_code >= 400:
                    time.sleep(0.2)
                    continue
                job = response.json()
                lease = {**self.headers, "X-Lease-Token": job["lease_token"]}
                job_id = job["id"]
                http.post(f"/api/jobs/{job_id}/ack", headers=lease).raise_for_status()
                http.post(
                    f"/api/jobs/{job_id}/progress",
                    json={
                        "progress": 0.3,
                        "stage": "serving",
                        "stage_progress": 0.3,
                        "served_url": self.served_url,
                    },
                    headers=lease,
                ).raise_for_status()
                digest = sha256_bytes(self.output)
                init = http.post(
                    f"/api/jobs/{job_id}/output",
                    json={
                        "filename": job["output"]["name"],
                        "size_bytes": len(self.output),
                        "sha256": digest,
                    },
                    headers=lease,
                )
                init.raise_for_status()
                upload = init.json()["upload"]
                chunk_size = int(upload["chunk_size"])
                for index in range(int(upload["chunk_count"])):
                    chunk = self.output[index * chunk_size : (index + 1) * chunk_size]
                    http.put(
                        f"/api/jobs/{job_id}/output/{upload['upload_id']}/chunks/{index}",
                        content=chunk,
                        headers={**lease, "Content-Type": "application/octet-stream"},
                    ).raise_for_status()
                http.post(
                    f"/api/jobs/{job_id}/output/{upload['upload_id']}/finalize",
                    headers=lease,
                ).raise_for_status()
                http.post(
                    f"/api/jobs/{job_id}/complete",
                    json={"output_upload_id": upload["upload_id"]},
                    headers=lease,
                ).raise_for_status()
                break


def test_sdk_web_job_methods(live_server, tmp_path):
    client = RenderNodeClient(live_server["url"], output_dir=tmp_path / "out", timeout=20.0)
    try:
        shot = client.submit_web_shot(
            PAGE_URL,
            width=1024,
            height=768,
            scale=2,
            wait_ms=500,
            format="jpeg",
            quality=88,
            actions=[{"type": "click", "selector": "#go"}],
            headers={"X-Map": "city"},
            cookies=[{"name": "session", "value": "abc", "path": "/"}],
            capture_console=True,
            capture_network=True,
            metadata={"kind": "sdk"},
        )
        assert shot.job_type == "web_shot"
        assert shot.output_kind == "jpeg"
        assert shot.output_name == "example.com.jpg"
        assert shot.spec["url"] == PAGE_URL
        assert shot.spec["width"] == 1024 and shot.spec["height"] == 768
        assert shot.spec["scale"] == 2 and shot.spec["quality"] == 88
        assert shot.spec["actions"] == [{"type": "click", "selector": "#go"}]
        assert shot.spec["headers"] == {"X-Map": "city"}
        assert shot.spec["cookies"] == [
            {"name": "session", "value": "abc", "path": "/", "secure": False}
        ]
        assert shot.spec["capture_console"] is True
        assert shot.spec["capture_network"] is True
        assert shot.served_url is None
        client.delete_job(shot.id)

        view = client.submit_view(PAGE_URL, output_name="map-shots")
        assert view.job_type == "view"
        assert view.output_kind == "zip"
        assert view.output_name == "map-shots.zip"
        assert view.spec == {"url": PAGE_URL}
        client.delete_job(view.id)

        zip_path = tmp_path / "site.zip"
        zip_path.write_bytes(SITE_ZIP)
        worker = _pair_http(live_server["url"], "SDK Serve iPhone")
        served_url = "http://192.168.1.50:8080/"
        fake = ServeHttpFakeWorker(
            live_server["url"], worker, served_url=served_url, output=ACCESS_LOG
        ).start()
        try:
            serve = client.submit_serve(
                zip_path,
                serve_seconds=120,
                port=8080,
                index="index.html",
                token="map-token_1234",
                metadata={"kind": "sdk"},
            )
            assert serve.job_type == "serve"
            assert serve.output_kind == "json"
            assert serve.output_name == "site-access.json"
            assert serve.spec == {
                "serve_seconds": 120,
                "port": 8080,
                "index": "index.html",
                "token": "map-token_1234",
            }

            assert client.wait_for_served_url(serve, timeout=20) == served_url
            result = client.wait(serve.id, timeout=20)
            assert result.worker is True
            assert result.output_file.name == "site-access.json"
            assert result.output_file.read_bytes() == ACCESS_LOG
        finally:
            fake.stop = True
            fake.join()
            try:
                client.delete_job(serve.id)
            except Exception:
                pass
    finally:
        client.close()
