"""SDK tests against a real uvicorn server and an HTTP fake worker."""

from __future__ import annotations

import time

import httpx
import pytest

from conftest import AGENT_TOKEN
from helpers import (
    PROTOCOL_VERSION,
    HttpFakeWorker,
    make_mp4,
    pair_worker,
    sha256_bytes,
)
from rendernode import (
    LocalFallbackResult,
    RenderNodeClient,
    RenderNodeError,
    RenderNodeJobError,
    RenderNodeTimeoutError,
)

INPUT = make_mp4(duration=2.0, filler=b"sdk-input")


def _pair_http(url: str, name: str = "SDK iPhone") -> dict:
    with httpx.Client(base_url=url, timeout=10.0) as http:
        code = http.post("/api/pair/codes", json={}).json()["code"]
        paired = http.post(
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
        paired.raise_for_status()
        payload = paired.json()
        return {"worker_id": payload["worker_id"], "token": payload["token"]}


@pytest.fixture
def sdk(live_server, tmp_path):
    client = RenderNodeClient(live_server["url"], output_dir=tmp_path / "out")
    yield client
    client.close()


def test_sdk_full_flow_with_worker(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    worker = _pair_http(live_server["url"])
    fake = HttpFakeWorker(live_server["url"], worker).start()
    try:
        assert sdk.has_available_worker()
        job = sdk.submit(
            input_file=source,
            codec="hevc",
            resolution="1080p",
            quality="high",
            metadata={"agent": "sdk-test"},
            on_upload_progress=lambda sent, total: None,
        )
        assert job.state == "queued"
        progress_updates = []
        result = sdk.wait(job.id, timeout=20, on_progress=lambda j: progress_updates.append((j.state, j.stage, j.progress)))
        assert result.worker is True
        assert result.output_file.is_file()
        expected = make_mp4(duration=1.0, filler=b"http-encoded:" + job.id.encode())
        assert result.output_file.read_bytes() == expected
        assert result.sha256 == sha256_bytes(expected)
        assert result.size_bytes == len(expected)
        assert result.worker_id == worker["worker_id"]
        assert any(stage in ("encoding", "queued", "claimed") for _, stage, _ in progress_updates)
    finally:
        fake.stop = True
        fake.join()
        sdk.delete_job(job.id)


def test_sdk_job_failure_raises_and_never_pretends_success(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    worker = _pair_http(live_server["url"], "Failing iPhone")
    fake = HttpFakeWorker(live_server["url"], worker, fail_with=("ENCODER_UNAVAILABLE", "hardware encoder missing")).start()
    try:
        job = sdk.submit(input_file=source, codec="h264", resolution="720p")
        with pytest.raises(RenderNodeJobError) as caught:
            sdk.wait(job.id, timeout=20)
        assert caught.value.state == "failed"
        assert caught.value.error_code == "ENCODER_UNAVAILABLE"
        assert caught.value.job_id == job.id
        with pytest.raises(RenderNodeError):
            sdk.fetch(job.id)
    finally:
        fake.stop = True
        fake.join()


def test_sdk_wait_timeout(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    job = sdk.submit(input_file=source, codec="h264", resolution="720p")
    with pytest.raises(RenderNodeTimeoutError) as caught:
        sdk.wait(job.id, timeout=0.3, poll_interval=0.05)
    assert caught.value.code == "TIMEOUT"


def test_sdk_cancel_and_retry(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    job = sdk.submit(input_file=source, codec="h264", resolution="720p")
    canceled = sdk.cancel(job.id)
    assert canceled.state == "canceled"
    retried = sdk.retry(job.id)
    assert retried.id != job.id
    assert retried.raw["retry_of"] == job.id
    assert retried.state == "queued"


def test_worker_availability_helpers(live_server, sdk):
    assert sdk.has_available_worker() is False
    assert sdk.available_worker() is None
    assert sdk.wait_for_worker(timeout=0.2, poll_interval=0.05) is None
    worker = _pair_http(live_server["url"], "Available iPhone")
    with httpx.Client(base_url=live_server["url"], timeout=10.0) as http:
        http.post(
            "/api/workers/register",
            json={"name": "Available iPhone", "protocol_version": PROTOCOL_VERSION, "availability": "idle"},
            headers={"Authorization": f"Bearer {worker['token']}"},
        ).raise_for_status()
    found = sdk.wait_for_worker(timeout=2.0, poll_interval=0.05)
    assert found is not None
    assert found.id == worker["worker_id"]
    assert found.online is True and found.availability == "idle"
    assert sdk.has_available_worker()


def test_process_or_fallback_uses_local_encoder_when_no_worker(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    calls = {}

    def fallback(input_file, **options):
        calls["input"] = input_file
        calls["options"] = options
        out = tmp_path / "local.mp4"
        out.write_bytes(make_mp4(duration=1.0, filler=b"local-fallback"))
        return out

    result = sdk.process_or_fallback(
        source, fallback=fallback, worker_wait=0.2, codec="hevc", resolution="1080p", quality="high"
    )
    assert isinstance(result, LocalFallbackResult)
    assert result.worker is False
    assert result.reason == "no_worker"
    assert result.output_file.read_bytes() == make_mp4(duration=1.0, filler=b"local-fallback")
    assert calls["input"] == source
    assert calls["options"]["codec"] == "hevc"


def test_process_or_fallback_delegates_when_worker_exists(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    worker = _pair_http(live_server["url"], "Delegate iPhone")
    fake = HttpFakeWorker(live_server["url"], worker).start()
    fallback_called = []
    try:
        def fallback(*args, **kwargs):
            fallback_called.append(True)
            return tmp_path / "should-not-exist.mp4"

        result = sdk.process_or_fallback(source, fallback=fallback, worker_wait=3.0, codec="h264", resolution="720p", quality="medium")
        assert result.worker is True
        assert fallback_called == []
        assert result.output_file.read_bytes() == make_mp4(duration=1.0, filler=b"http-encoded:" + result.job_id.encode())
    finally:
        fake.stop = True
        fake.join()


def test_process_or_fallback_error_policy(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)

    def fallback(input_file, **options):
        out = tmp_path / "local-on-error.mp4"
        out.write_bytes(make_mp4(duration=1.0, filler=b"local-on-error"))
        return out

    worker = _pair_http(live_server["url"], "Error iPhone")
    fake = HttpFakeWorker(live_server["url"], worker, fail_with=("ENCODER_ERROR", "boom")).start()
    try:
        with pytest.raises(RenderNodeJobError):
            sdk.process_or_fallback(source, fallback=fallback, worker_wait=2.0, codec="h264")
        # Let the fake worker finish the failed job and become idle again.
        time.sleep(0.5)
        result = sdk.process_or_fallback(
            source, fallback=fallback, worker_wait=2.0, fallback_on_error=True, codec="h264"
        )
        assert isinstance(result, LocalFallbackResult)
        assert result.worker is False
        assert result.reason == "worker_failed"
    finally:
        fake.stop = True
        fake.join()


def test_process_without_worker_or_fallback_raises(live_server, sdk, tmp_path):
    source = tmp_path / "source.mp4"
    source.write_bytes(INPUT)
    with pytest.raises(RenderNodeError) as caught:
        sdk.process_or_fallback(source, worker_wait=0.1, codec="h264")
    assert caught.value.code == "NO_WORKER"


def test_sdk_reports_connection_errors():
    client = RenderNodeClient("http://127.0.0.1:1")
    with pytest.raises(RenderNodeError):
        client.health()
    client.close()
