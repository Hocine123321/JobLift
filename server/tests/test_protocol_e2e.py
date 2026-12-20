"""End-to-end protocol test on the Python side: no codecs, no iPhone, real HTTP.

A stand-in "device" speaks only the documented worker protocol against a live
server. It proves the server side of the pipeline (pair -> register -> lease ->
download input -> upload output -> verify -> download) and that the output
bytes arrive unchanged. The real hardware encode is covered by the iOS
pipeline tests and the on-device acceptance run.
"""

from __future__ import annotations

import threading

import httpx

from helpers import PROTOCOL_VERSION, HttpFakeWorker, make_mp4, sha256_bytes
from rendernode import RenderNodeClient


def test_protocol_e2e_via_sdk(live_server, tmp_path):
    url = live_server["url"]
    with httpx.Client(base_url=url, timeout=10.0) as http:
        code = http.post("/api/pair/codes", json={}).json()["code"]
        paired = http.post(
            "/api/pair/complete",
            json={
                "code": code,
                "worker_name": "Protocol Device",
                "model": "iPhone17,1",
                "os_version": "18.0",
                "app_version": "0.1.0",
                "protocol_version": PROTOCOL_VERSION,
            },
        ).json()
        token = paired["token"]
        headers = {"Authorization": f"Bearer {token}"}
        http.post(
            "/api/workers/register",
            json={
                "name": "Protocol Device",
                "protocol_version": PROTOCOL_VERSION,
                "capabilities": {"codecs": {"h264": {"encode": True, "hardware_encode": True}}},
                "availability": "idle",
            },
            headers=headers,
        ).raise_for_status()

    fake = HttpFakeWorker(url, {"token": token, "worker_id": paired["worker_id"]}).start()
    source = tmp_path / "sample.mp4"
    source.write_bytes(make_mp4(duration=3.0, filler=b"source-bytes"))
    client = RenderNodeClient(url, output_dir=tmp_path / "out")
    try:
        assert client.has_available_worker()
        job = client.submit(
            input_file=source,
            codec="h264",
            resolution="720p",
            fps=30,
            quality="high",
            metadata={"run": "protocol-e2e"},
        )
        result = client.wait(job.id, timeout=30)
        assert result.worker is True
        assert result.worker_id == paired["worker_id"]
        expected = make_mp4(duration=1.0, filler=b"http-encoded:" + job.id.encode())
        assert result.output_file.read_bytes() == expected
        assert result.sha256 == sha256_bytes(expected)
        view = client.get_job(job.id)
        assert view.state == "completed"
        assert view.raw["metadata"] == {"run": "protocol-e2e"}
        assert view.raw["output"]["available"] is True
    finally:
        client.close()
        fake.stop = True
        fake.join()


def test_two_workers_only_one_job_at_a_time(live_server, tmp_path):
    url = live_server["url"]
    workers = []
    with httpx.Client(base_url=url, timeout=10.0) as http:
        for name in ("Phone One", "Phone Two"):
            code = http.post("/api/pair/codes", json={}).json()["code"]
            paired = http.post(
                "/api/pair/complete",
                json={
                    "code": code,
                    "worker_name": name,
                    "model": "iPhone",
                    "os_version": "18.0",
                    "app_version": "0.1.0",
                    "protocol_version": PROTOCOL_VERSION,
                },
            ).json()
            workers.append(paired)
    client = RenderNodeClient(url, output_dir=tmp_path / "out")
    fakes = []
    try:
        # Register both workers as idle, then submit two jobs.
        for paired in workers:
            with httpx.Client(base_url=url, timeout=10.0) as http:
                http.post(
                    "/api/workers/register",
                    json={"name": "w", "protocol_version": PROTOCOL_VERSION, "availability": "idle"},
                    headers={"Authorization": f"Bearer {paired['token']}"},
                ).raise_for_status()
        claim_barrier = threading.Barrier(2)
        for paired in workers:
            fakes.append(
                HttpFakeWorker(
                    url,
                    {"token": paired["token"], "worker_id": paired["worker_id"]},
                    claim_barrier=claim_barrier,
                ).start()
            )
        source = tmp_path / "sample.mp4"
        source.write_bytes(make_mp4(duration=1.0))
        first = client.submit(input_file=source, codec="h264", resolution="720p")
        second = client.submit(input_file=source, codec="h264", resolution="720p")
        done_first = client.wait(first.id, timeout=30)
        done_second = client.wait(second.id, timeout=30)
        assert done_first.worker_id != done_second.worker_id
        assert done_first.output_file.read_bytes().endswith(first.id.encode())
        assert done_second.output_file.read_bytes().endswith(second.id.encode())
    finally:
        client.close()
        for fake in fakes:
            fake.stop = True
            fake.join()
