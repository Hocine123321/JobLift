"""Job lifecycle tests: queue, leases, progress, cancel, retry, outputs."""

from __future__ import annotations

import time

from conftest import AGENT_TOKEN
from helpers import (
    claim,
    heartbeats,
    lease_headers,
    make_mp4,
    pair_worker,
    register_worker,
    run_worker_job,
    sha256_bytes,
    upload_input,
    wait_until,
)

INPUT = make_mp4(duration=2.0, filler=b"input-video")


def submit_job(client, *, upload_id=None, headers=None, **overrides):
    identifiers = upload_id or upload_input(client, INPUT, headers=headers)["upload_id"]
    body = {
        "input_upload_id": identifiers,
        "job_type": "transcode",
        "codec": "h264",
        "resolution": "720p",
        "fps": 30,
        "quality": "high",
        "audio": {"mode": "aac", "bitrate_kbps": 128, "channels": 2},
        "priority": 0,
        "metadata": {"agent": "test"},
    }
    body.update(overrides)
    response = client.post("/api/jobs", json=body, headers=headers or {})
    assert response.status_code == 201, response.text
    return response.json()


def setup_worker(client, name="Worker"):
    worker = pair_worker(client, name)
    register_worker(client, worker)
    return worker


def test_end_to_end_job_flow(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    assert job["state"] == "queued"
    assert job["metadata"] == {"agent": "test"}
    assert job["fps"] == 30
    assert job["audio"]["bitrate_kbps"] == 128
    assert job["output"]["name"].endswith(".mp4")

    worker = setup_worker(client)
    completed = run_worker_job(client, worker)
    assert completed is not None
    assert completed["id"] == job["id"]
    assert completed["state"] == "completed"
    assert completed["progress"] == 1.0
    assert completed["error"] is None
    output = completed["output"]
    assert output["available"] is True
    assert output["size_bytes"] > 0
    assert output["sha256"] == output["sha256"].lower() and len(output["sha256"]) == 64

    downloaded = client.get(f"/api/jobs/{job['id']}/output")
    assert downloaded.status_code == 200
    assert downloaded.headers["content-type"] == "video/mp4"
    expected = make_mp4(duration=1.0, filler=b"encoded:" + job["id"].encode())
    assert downloaded.content == expected
    assert sha256_bytes(downloaded.content) == output["sha256"]

    # Worker released; status shows idle again.
    status = client.get("/api/workers/status").json()
    assert status["workers"][0]["availability"] == "idle"
    assert status["workers"][0]["current_job_id"] is None


def test_worker_payload_contains_full_spec_and_no_server_paths(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"], resolution="1080p", codec="hevc", job_type="hevc", quality=None, video_bitrate_kbps=4500)
    worker = setup_worker(client)
    payload = claim(client, worker)
    assert payload["id"] == job["id"]
    assert payload["codec"] == "hevc"
    assert payload["resolution"] == "1080p"
    assert payload["video_bitrate_kbps"] == 4500
    assert payload["quality"] is None
    assert payload["input"]["size_bytes"] == len(INPUT)
    assert payload["input"]["sha256"] == sha256_bytes(INPUT)
    assert payload["input"]["url"] == f"/api/jobs/{job['id']}/input"
    assert payload["lease_token"]
    assert "output_path" not in payload and "input_path" not in payload


def test_input_download_supports_range_and_requires_lease(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    partial = client.get(payload["input"]["url"], headers={**headers, "Range": "bytes=0-15"})
    assert partial.status_code == 206
    assert partial.content == INPUT[:16]
    assert partial.headers["content-range"] == f"bytes 0-15/{len(INPUT)}"
    no_lease = client.get(payload["input"]["url"], headers=worker["headers"])
    assert no_lease.status_code == 410
    bogus = client.get(payload["input"]["url"], headers={**worker["headers"], "X-Lease-Token": "wrong"})
    assert bogus.status_code == 410


def test_priority_then_fifo_order(client):
    worker = setup_worker(client)
    upload_id = upload_input(client, INPUT)["upload_id"]
    low = submit_job(client, upload_id=upload_id, priority=0)
    high = submit_job(client, upload_id=upload_id, priority=5)
    mid_a = submit_job(client, upload_id=upload_id, priority=2)
    mid_b = submit_job(client, upload_id=upload_id, priority=2)
    first = claim(client, worker)
    assert first["id"] == high["id"]
    # Release so the next claim can take another job without completing the first.
    release = client.post(
        f"/api/jobs/{first['id']}/release",
        json={"reason": "test"},
        headers=lease_headers(worker, first),
    )
    assert release.status_code == 200
    assert release.json()["state"] == "queued"
    second = claim(client, worker)
    assert second["id"] == mid_a["id"]
    assert low["id"] not in (first["id"], second["id"])
    assert mid_b["id"] != second["id"]


def test_progress_is_recorded_and_validated(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    ack = client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    assert ack.status_code == 200
    bad = client.post(
        f"/api/jobs/{job['id']}/progress",
        json={"progress": 0.5, "stage": "encoding", "stage_progress": 0.5, "encoded_seconds": 5, "total_seconds": 1},
        headers=headers,
    )
    assert bad.status_code == 422
    good = client.post(
        f"/api/jobs/{job['id']}/progress",
        json={"progress": 0.25, "stage": "encoding", "stage_progress": 0.5, "encoded_seconds": 1.0, "total_seconds": 4.0, "speed": 2.5, "eta_seconds": 1.2},
        headers=headers,
    )
    assert good.status_code == 200
    view = client.get(f"/api/jobs/{job['id']}").json()
    assert view["state"] == "processing"
    assert view["progress"] == 0.25
    assert view["speed"] == 2.5
    assert view["eta_seconds"] == 1.2
    assert view["attempts"] == 1


def test_lease_expiry_requeues_and_stale_worker_is_fenced(client, settings_factory):
    from fastapi.testclient import TestClient
    from rendernode.api.app import create_app

    settings = settings_factory(lease_seconds=0.3, sweeper_interval_seconds=0.1)
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as fast:
        upload = upload_input(fast, INPUT)
        job = submit_job(fast, upload_id=upload["upload_id"], max_attempts=2)
        phone_a = setup_worker(fast, "Phone A")
        phone_b = setup_worker(fast, "Phone B")
        payload_a = claim(fast, phone_a)
        assert payload_a["id"] == job["id"]
        headers_a = lease_headers(phone_a, payload_a)
        assert fast.post(f"/api/jobs/{job['id']}/ack", headers=headers_a).status_code == 200
        # Wait for the lease to expire and the sweeper to requeue the job.
        view = wait_until(lambda: fast.get(f"/api/jobs/{job['id']}").json()["state"] == "queued" and fast.get(f"/api/jobs/{job['id']}").json(), timeout=3.0)
        assert view["worker_id"] is None
        # Phone B picks it up.
        payload_b = claim(fast, phone_b)
        assert payload_b["id"] == job["id"]
        headers_b = lease_headers(phone_b, payload_b)
        assert fast.post(f"/api/jobs/{job['id']}/ack", headers=headers_b).status_code == 200
        # Phone A wakes up with a stale lease: everything it tries must be refused.
        stale_progress = fast.post(
            f"/api/jobs/{job['id']}/progress",
            json={"progress": 0.9, "stage": "encoding", "stage_progress": 0.9},
            headers=headers_a,
        )
        assert stale_progress.status_code == 410
        stale_fail = fast.post(
            f"/api/jobs/{job['id']}/fail",
            json={"code": "WORKER_LOST", "message": "late", "retryable": False},
            headers=headers_a,
        )
        assert stale_fail.status_code == 410
        # Even the correct lease token from phone A must not work for phone B's claim.
        hb_a = heartbeats(fast, phone_a, current_job_id=job["id"], lease_token=payload_a["lease_token"])
        assert hb_a["lease"]["lease_valid"] is False
        # Phone B completes successfully.
        data = make_mp4(duration=1.0, filler=b"phone-b-output")
        digest = sha256_bytes(data)
        init = fast.post(
            f"/api/jobs/{job['id']}/output",
            json={"filename": "out.mp4", "size_bytes": len(data), "sha256": digest},
            headers=headers_b,
        ).json()["upload"]
        chunk_size = int(init["chunk_size"])
        for index in range(int(init["chunk_count"])):
            fast.put(
                f"/api/jobs/{job['id']}/output/{init['upload_id']}/chunks/{index}",
                content=data[index * chunk_size : (index + 1) * chunk_size],
                headers=headers_b,
            )
        done = fast.post(
            f"/api/jobs/{job['id']}/complete",
            json={"output_upload_id": init["upload_id"]},
            headers=headers_b,
        )
        assert done.status_code == 200
        assert done.json()["state"] == "completed"
        assert done.json()["worker_id"] == phone_b["worker_id"]
        assert fast.get(f"/api/jobs/{job['id']}/output").content == data


def test_lease_exhaustion_marks_failed(settings_factory):
    from fastapi.testclient import TestClient
    from rendernode.api.app import create_app

    settings = settings_factory(lease_seconds=0.25, sweeper_interval_seconds=0.1)
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as fast:
        upload = upload_input(fast, INPUT)
        job = submit_job(fast, upload_id=upload["upload_id"], max_attempts=1)
        worker = setup_worker(fast)
        payload = claim(fast, worker)
        assert fast.post(f"/api/jobs/{job['id']}/ack", headers=lease_headers(worker, payload)).status_code == 200
        failed = wait_until(lambda: (lambda v: v if v["state"] == "failed" else None)(fast.get(f"/api/jobs/{job['id']}").json()), timeout=3.0)
        assert failed["error"]["code"] == "WORKER_LOST"


def test_retryable_failure_requeues_then_fails_at_max_attempts(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"], max_attempts=2)
    worker = setup_worker(client)
    first = claim(client, worker)
    headers = lease_headers(worker, first)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    failed = client.post(
        f"/api/jobs/{job['id']}/fail",
        json={"code": "ENCODER_BUSY", "message": "encoder temporarily unavailable", "retryable": True},
        headers=headers,
    )
    assert failed.status_code == 200
    assert failed.json()["state"] == "queued"
    assert failed.json()["attempts"] == 1
    # Backoff is 2 seconds at attempt 1; wait it out, claim again.
    def ready():
        response = client.post("/api/jobs/next", json={"wait_seconds": 0}, headers=worker["headers"])
        return response.json() if response.status_code == 200 else None

    second = wait_until(ready, timeout=4.0)
    assert second["id"] == job["id"]
    headers = lease_headers(worker, second)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    terminal = client.post(
        f"/api/jobs/{job['id']}/fail",
        json={"code": "ENCODER_BUSY", "message": "still unavailable", "retryable": True},
        headers=headers,
    )
    assert terminal.status_code == 200
    assert terminal.json()["state"] == "failed"
    assert terminal.json()["error"]["code"] == "ENCODER_BUSY"


def test_non_retryable_failure_is_terminal_and_does_not_create_output(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    failed = client.post(
        f"/api/jobs/{job['id']}/fail",
        json={"code": "UNSUPPORTED_CODEC", "message": "HEVC encoder not present", "retryable": False},
        headers=headers,
    )
    assert failed.json()["state"] == "failed"
    assert failed.json()["output"]["available"] is False
    assert client.get(f"/api/jobs/{job['id']}/output").status_code == 409


def test_cancel_queued_job_immediately(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    canceled = client.post(f"/api/jobs/{job['id']}/cancel")
    assert canceled.status_code == 200
    assert canceled.json()["state"] == "canceled"
    assert canceled.json()["error"]["code"] == "CANCELED"
    worker = setup_worker(client)
    assert claim(client, worker) is None


def test_cancel_active_job_is_delivered_to_worker_and_ends_canceled(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    requested = client.post(f"/api/jobs/{job['id']}/cancel", headers={"Authorization": f"Bearer {AGENT_TOKEN}"})
    assert requested.json()["cancel_requested"] is True
    # Worker learns about it on progress or heartbeat.
    progress = client.post(
        f"/api/jobs/{job['id']}/progress",
        json={"progress": 0.4, "stage": "encoding", "stage_progress": 0.4},
        headers=headers,
    )
    assert progress.json()["cancel_requested"] is True
    hb = heartbeats(client, worker, current_job_id=job["id"], lease_token=payload["lease_token"])
    assert hb["lease"]["cancel_requested"] is True
    result = client.post(
        f"/api/jobs/{job['id']}/fail",
        json={"code": "CANCELED", "message": "stopped on request", "retryable": True},
        headers=headers,
    )
    assert result.status_code == 200
    assert result.json()["state"] == "canceled"
    assert result.json()["output"]["available"] is False


def test_cancel_requested_without_worker_response_ends_at_lease_expiry(settings_factory):
    from fastapi.testclient import TestClient
    from rendernode.api.app import create_app

    settings = settings_factory(lease_seconds=0.3, sweeper_interval_seconds=0.1)
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as fast:
        upload = upload_input(fast, INPUT)
        job = submit_job(fast, upload_id=upload["upload_id"], max_attempts=3)
        worker = setup_worker(fast)
        payload = claim(fast, worker)
        fast.post(f"/api/jobs/{job['id']}/ack", headers=lease_headers(worker, payload))
        fast.post(f"/api/jobs/{job['id']}/cancel")
        view = wait_until(lambda: (lambda v: v if v["state"] == "canceled" else None)(fast.get(f"/api/jobs/{job['id']}").json()), timeout=3.0)
        assert view["error"]["code"] == "CANCELED"


def test_retry_creates_new_job_referencing_original(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"], video_bitrate_kbps=1800, quality=None)
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    client.post(f"/api/jobs/{job['id']}/fail", json={"code": "ENCODER_ERROR", "message": "boom"}, headers=headers)
    retried = client.post(f"/api/jobs/{job['id']}/retry")
    assert retried.status_code == 201
    body = retried.json()
    assert body["id"] != job["id"]
    assert body["state"] == "queued"
    assert body["retry_of"] == job["id"]
    assert body["video_bitrate_kbps"] == 1800
    assert body["resolution"] == job["resolution"]


def test_release_requeues_without_using_an_attempt(client):
    upload = upload_input(client, INPUT)
    job = submit_job(client, upload_id=upload["upload_id"])
    worker = setup_worker(client)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    client.post(f"/api/jobs/{job['id']}/ack", headers=headers)
    released = client.post(f"/api/jobs/{job['id']}/release", json={"reason": "thermal_throttled"}, headers=headers)
    assert released.status_code == 200
    assert released.json()["state"] == "queued"
    assert released.json()["attempts"] == 1
    again = claim(client, worker)
    assert again["id"] == job["id"]


def test_worker_busy_and_paused(client):
    upload_id = upload_input(client, INPUT)["upload_id"]
    submit_job(client, upload_id=upload_id)
    submit_job(client, upload_id=upload_id)
    worker = setup_worker(client)
    first = claim(client, worker)
    busy = client.post("/api/jobs/next", json={"wait_seconds": 0}, headers=worker["headers"])
    assert busy.status_code == 409
    assert busy.json()["error"]["code"] == "WORKER_BUSY"
    client.post(f"/api/jobs/{first['id']}/release", json={"reason": "done"}, headers=lease_headers(worker, first))
    heartbeats(client, worker, availability="paused")
    paused = client.post("/api/jobs/next", json={"wait_seconds": 0}, headers=worker["headers"])
    assert paused.status_code == 409
    assert paused.json()["error"]["code"] == "WORKER_PAUSED"


def test_next_long_poll_returns_204_when_empty(client):
    worker = setup_worker(client)
    started = time.monotonic()
    response = client.post("/api/jobs/next", json={"wait_seconds": 0.4}, headers=worker["headers"])
    assert response.status_code == 204
    assert time.monotonic() - started >= 0.3


def test_jobs_list_and_delete(client):
    upload = upload_input(client, INPUT)
    job_a = submit_job(client, upload_id=upload["upload_id"])
    job_b = submit_job(client, upload_id=upload["upload_id"])
    listed = client.get("/api/jobs", params={"state": "queued"}).json()["jobs"]
    assert {item["id"] for item in listed} == {job_a["id"], job_b["id"]}
    # An active job cannot be deleted.
    worker = setup_worker(client)
    payload = claim(client, worker)
    busy_delete = client.delete(f"/api/jobs/{payload['id']}")
    assert busy_delete.status_code == 409
    client.post(f"/api/jobs/{payload['id']}/cancel", headers=worker["headers"])
    assert client.delete(f"/api/jobs/{payload['id']}").status_code == 204
    assert client.get(f"/api/jobs/{payload['id']}").status_code == 404


def test_worker_job_list_includes_queue_and_own_jobs(client):
    upload = upload_input(client, INPUT)
    first = submit_job(client, upload_id=upload["upload_id"])
    second = submit_job(client, upload_id=upload["upload_id"])
    phone_a = setup_worker(client, "Phone A")
    phone_b = setup_worker(client, "Phone B")
    claimed = claim(client, phone_a)
    remaining = second if claimed["id"] == first["id"] else first
    assert remaining["id"] != claimed["id"]
    listed_a = client.get("/api/jobs", headers=phone_a["headers"]).json()["jobs"]
    listed_b = client.get("/api/jobs", headers=phone_b["headers"]).json()["jobs"]
    ids_a = {item["id"] for item in listed_a}
    ids_b = {item["id"] for item in listed_b}
    assert remaining["id"] in ids_a and claimed["id"] in ids_a
    assert claimed["id"] not in ids_b
    assert remaining["id"] in ids_b
