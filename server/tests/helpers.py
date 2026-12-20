"""Test helpers: synthetic MP4 files, upload helpers and a protocol-level fake worker."""

from __future__ import annotations

import hashlib
import struct
import threading
import time
from pathlib import Path
from typing import Any

import httpx

PROTOCOL_VERSION = 1


def _box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4s", len(payload) + 8, box_type) + payload


def make_mp4(duration: float = 1.0, filler: bytes = b"media-data", brand: bytes = b"isom") -> bytes:
    """Build a tiny but structurally valid ISO BMFF file.

    It has no real codecs, so only the server-side container validator (not
    AVFoundation) accepts it. The iPhone pipeline tests use real assets.
    """

    timescale = 1000
    payload = bytearray()
    payload += b"\x00\x00\x00\x00"  # version 0 + flags
    payload += struct.pack(">IIII", 0, 0, timescale, max(1, int(duration * timescale)))
    payload += struct.pack(">I", 0x00010000)  # rate
    payload += struct.pack(">H", 0x0100)  # volume
    payload += b"\x00" * 10
    payload += b"\x00" * 36  # matrix
    payload += b"\x00" * 24  # predefined
    payload += struct.pack(">I", 2)  # next track id
    mvhd = _box(b"mvhd", bytes(payload))
    tkhd = _box(b"tkhd", b"\x00" * 84)
    trak = _box(b"trak", tkhd)
    moov = _box(b"moov", mvhd + trak)
    ftyp = _box(b"ftyp", brand + struct.pack(">I", 0x200) + b"isomiso2mp41")
    mdat = _box(b"mdat", filler)
    return ftyp + moov + mdat


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def upload_input(client, data: bytes, filename: str = "clip.mp4", headers: dict[str, str] | None = None) -> dict[str, Any]:
    response = client.post(
        "/api/uploads/inputs",
        json={"filename": filename, "size_bytes": len(data), "sha256": sha256_bytes(data)},
        headers=headers or {},
    )
    assert response.status_code == 201, response.text
    upload = response.json()["upload"]
    chunk_size = int(upload["chunk_size"])
    for index in range(int(upload["chunk_count"])):
        chunk = data[index * chunk_size : (index + 1) * chunk_size]
        put = client.put(
            f"/api/uploads/{upload['upload_id']}/chunks/{index}",
            content=chunk,
            headers={"Content-Type": "application/octet-stream", **(headers or {})},
        )
        assert put.status_code == 200, put.text
    finalized = client.post(f"/api/uploads/{upload['upload_id']}/finalize", headers=headers or {})
    assert finalized.status_code == 200, finalized.text
    result = finalized.json()["upload"]
    assert result["complete"] is True
    return result


def pair_worker(client, name: str = "Test iPhone") -> dict[str, Any]:
    code_response = client.post("/api/pair/codes", json={})
    assert code_response.status_code == 200, code_response.text
    code = code_response.json()["code"]
    paired = client.post(
        "/api/pair/complete",
        json={
            "code": code,
            "worker_name": name,
            "model": "iPhone17,1",
            "os_version": "18.0",
            "app_version": "0.1.0",
            "protocol_version": PROTOCOL_VERSION,
        },
    )
    assert paired.status_code == 200, paired.text
    payload = paired.json()
    return {
        "worker_id": payload["worker_id"],
        "token": payload["token"],
        "headers": {"Authorization": f"Bearer {payload['token']}"},
        "server": payload["server"],
    }


def register_worker(
    client,
    worker: dict[str, Any],
    *,
    availability: str = "idle",
    codecs: dict[str, Any] | None = None,
    thermal_state: str = "nominal",
) -> dict[str, Any]:
    response = client.post(
        "/api/workers/register",
        json={
            "name": "Test iPhone",
            "model": "iPhone17,1",
            "os_version": "18.0",
            "app_version": "0.1.0",
            "protocol_version": PROTOCOL_VERSION,
            "capabilities": {
                "codecs": codecs
                if codecs is not None
                else {
                    "h264": {"encode": True, "hardware_encode": True, "decode": True, "hardware_decode": True},
                    "hevc": {"encode": True, "hardware_encode": True, "decode": True, "hardware_decode": True},
                },
                "encoders": [{"codec": "h264", "hardware": True, "id": "com.apple.videotoolbox.videoencoder.ave.avc"}],
                "supports_mux": True,
                "hardware_encoding_mode": "prefer",
            },
            "thermal_state": thermal_state,
            "battery_level": 0.8,
            "is_charging": True,
            "low_power_mode": False,
            "availability": availability,
        },
        headers=worker["headers"],
    )
    assert response.status_code == 200, response.text
    return response.json()


def heartbeats(client, worker: dict[str, Any], *, current_job_id: str | None = None, lease_token: str | None = None, availability: str | None = None) -> dict[str, Any]:
    body: dict[str, Any] = {"thermal_state": "nominal", "battery_level": 0.8, "is_charging": True}
    if current_job_id:
        body["current_job_id"] = current_job_id
    if lease_token:
        body["lease_token"] = lease_token
    if availability:
        body["availability"] = availability
    response = client.post("/api/workers/heartbeat", json=body, headers=worker["headers"])
    assert response.status_code == 200, response.text
    return response.json()


def claim(client, worker: dict[str, Any], wait: float = 0.0) -> dict[str, Any] | None:
    response = client.post("/api/jobs/next", json={"wait_seconds": wait}, headers=worker["headers"])
    if response.status_code == 204:
        return None
    assert response.status_code == 200, response.text
    return response.json()


def lease_headers(worker: dict[str, Any], job: dict[str, Any]) -> dict[str, str]:
    return {**worker["headers"], "X-Lease-Token": job["lease_token"]}


def run_worker_job(
    client,
    worker: dict[str, Any],
    *,
    output: bytes | None = None,
    progress: bool = True,
    ack: bool = True,
) -> dict[str, Any] | None:
    """A protocol-level stand-in worker: claim, download, ack, 'encode', upload, complete."""

    job = claim(client, worker)
    if job is None:
        return None
    headers = lease_headers(worker, job)
    job_id = job["id"]
    downloaded = client.get(job["input"]["url"], headers=headers)
    assert downloaded.status_code == 200, downloaded.text
    if ack:
        ack_response = client.post(f"/api/jobs/{job_id}/ack", headers=headers)
        assert ack_response.status_code == 200, ack_response.text
    if progress:
        step = client.post(
            f"/api/jobs/{job_id}/progress",
            json={
                "progress": 0.5,
                "stage": "encoding",
                "stage_progress": 0.5,
                "encoded_seconds": 0.5,
                "total_seconds": 1.0,
                "speed": 1.2,
                "eta_seconds": 0.42,
            },
            headers=headers,
        )
        assert step.status_code == 200, step.text
    data = output if output is not None else make_mp4(duration=1.0, filler=b"encoded:" + job_id.encode())
    digest = sha256_bytes(data)
    init = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": job["output"]["name"], "size_bytes": len(data), "sha256": digest},
        headers=headers,
    )
    assert init.status_code == 200, init.text
    upload = init.json()["upload"]
    chunk_size = int(upload["chunk_size"])
    for index in range(int(upload["chunk_count"])):
        chunk = data[index * chunk_size : (index + 1) * chunk_size]
        put = client.put(
            f"/api/jobs/{job_id}/output/{upload['upload_id']}/chunks/{index}",
            content=chunk,
            headers={**headers, "Content-Type": "application/octet-stream"},
        )
        assert put.status_code == 200, put.text
    fin = client.post(f"/api/jobs/{job_id}/output/{upload['upload_id']}/finalize", headers=headers)
    assert fin.status_code == 200, fin.text
    complete = client.post(
        f"/api/jobs/{job_id}/complete",
        json={"output_upload_id": upload["upload_id"]},
        headers=headers,
    )
    assert complete.status_code == 200, complete.text
    return complete.json()


def wait_until(predicate, timeout: float = 5.0, interval: float = 0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    raise AssertionError("condition was not met before timeout")


class HttpFakeWorker:
    """Runs the worker protocol over real HTTP in a background thread (for SDK tests)."""

    def __init__(
        self,
        base_url: str,
        worker: dict[str, Any],
        *,
        fail_with: tuple[str, str] | None = None,
        claim_barrier: threading.Barrier | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.headers = {"Authorization": f"Bearer {worker['token']}"}
        self.fail_with = fail_with
        self.claim_barrier = claim_barrier
        self.stop = False
        self.thread = None
        self.ready = None

    def start(self) -> "HttpFakeWorker":
        import threading

        self.ready = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        if not self.ready.wait(timeout=10):
            raise AssertionError("fake worker did not register in time")
        return self

    def join(self, timeout: float = 10.0) -> None:
        if self.thread is not None:
            self.thread.join(timeout)

    def _run(self) -> None:
        with httpx.Client(base_url=self.base_url, timeout=30.0) as http:
            reg = http.post(
                "/api/workers/register",
                json={
                    "name": "HTTP Fake iPhone",
                    "model": "iPhone17,1",
                    "os_version": "18.0",
                    "app_version": "0.1.0",
                    "protocol_version": PROTOCOL_VERSION,
                    "capabilities": {
                        "codecs": {
                            "h264": {"encode": True, "hardware_encode": True},
                            "hevc": {"encode": True, "hardware_encode": True},
                        },
                        "supports_mux": True,
                        "max_long_edge": 3840,
                        "max_short_edge": 2160,
                    },
                    "availability": "idle",
                },
                headers=self.headers,
            )
            reg.raise_for_status()
            if self.ready is not None:
                self.ready.set()
            last_seen_job = time.monotonic()
            while not self.stop:
                response = http.post("/api/jobs/next", json={"wait_seconds": 0.3}, headers=self.headers)
                if response.status_code == 204:
                    if time.monotonic() - last_seen_job > 1.0:
                        http.post("/api/workers/heartbeat", json={"availability": "idle"}, headers=self.headers)
                        last_seen_job = time.monotonic()
                    continue
                if response.status_code >= 400:
                    time.sleep(0.2)
                    continue
                job = response.json()
                lease = {**self.headers, "X-Lease-Token": job["lease_token"]}
                job_id = job["id"]
                if self.fail_with is not None:
                    code, message = self.fail_with
                    http.post(
                        f"/api/jobs/{job_id}/fail",
                        json={"code": code, "message": message, "retryable": False},
                        headers=lease,
                    )
                    continue
                if self.claim_barrier is not None:
                    self.claim_barrier.wait(timeout=10.0)
                http.post(f"/api/jobs/{job_id}/ack", headers=lease)
                http.post(
                    f"/api/jobs/{job_id}/progress",
                    json={"progress": 0.6, "stage": "encoding", "stage_progress": 0.6, "encoded_seconds": 0.6, "total_seconds": 1.0, "speed": 2.0, "eta_seconds": 0.2},
                    headers=lease,
                )
                data = make_mp4(duration=1.0, filler=b"http-encoded:" + job_id.encode())
                digest = sha256_bytes(data)
                init = http.post(
                    f"/api/jobs/{job_id}/output",
                    json={"filename": job["output"]["name"], "size_bytes": len(data), "sha256": digest},
                    headers=lease,
                )
                upload = init.json()["upload"]
                chunk_size = int(upload["chunk_size"])
                for index in range(int(upload["chunk_count"])):
                    chunk = data[index * chunk_size : (index + 1) * chunk_size]
                    http.put(
                        f"/api/jobs/{job_id}/output/{upload['upload_id']}/chunks/{index}",
                        content=chunk,
                        headers={**lease, "Content-Type": "application/octet-stream"},
                    ).raise_for_status()
                http.post(f"/api/jobs/{job_id}/output/{upload['upload_id']}/finalize", headers=lease).raise_for_status()
                http.post(
                    f"/api/jobs/{job_id}/complete",
                    json={"output_upload_id": upload["upload_id"]},
                    headers=lease,
                ).raise_for_status()
                last_seen_job = time.monotonic()
