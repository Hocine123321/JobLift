"""Upload integrity, output verification, validation and retention tests."""

from __future__ import annotations

import time
from pathlib import Path

from fastapi.testclient import TestClient

from helpers import (
    claim,
    lease_headers,
    make_mp4,
    pair_worker,
    register_worker,
    run_worker_job,
    sha256_bytes,
    upload_input,
)

INPUT = make_mp4(duration=2.0, filler=b"input-video")


def _submit(client, upload_id, **overrides):
    body = {
        "input_upload_id": upload_id,
        "job_type": "transcode",
        "codec": "h264",
        "resolution": "720p",
        "fps": 30,
        "quality": "high",
    }
    body.update(overrides)
    return client.post("/api/jobs", json=body)


def _started_job(client):
    upload = upload_input(client, INPUT)
    assert _submit(client, upload["upload_id"]).status_code == 201
    worker = pair_worker(client)
    register_worker(client, worker)
    payload = claim(client, worker)
    headers = lease_headers(worker, payload)
    ack = client.post(f"/api/jobs/{payload['id']}/ack", headers=headers)
    assert ack.status_code == 200
    return worker, payload, headers


def _upload_output_chunks(client, job_id, headers, data, *, upload_id=None, filename="out.mp4") -> dict:
    digest = sha256_bytes(data)
    if upload_id is None:
        init = client.post(
            f"/api/jobs/{job_id}/output",
            json={"filename": filename, "size_bytes": len(data), "sha256": digest},
            headers=headers,
        )
        assert init.status_code == 200, init.text
        upload = init.json()["upload"]
    else:
        upload = {"upload_id": upload_id, "chunk_size": 1024}
    chunk_size = int(upload["chunk_size"])
    count = (len(data) + chunk_size - 1) // chunk_size
    for index in range(count):
        response = client.put(
            f"/api/jobs/{job_id}/output/{upload['upload_id']}/chunks/{index}",
            content=data[index * chunk_size : (index + 1) * chunk_size],
            headers=headers,
        )
        assert response.status_code == 200, response.text
    return upload


def test_output_checksum_mismatch_is_rejected_and_restartable(client):
    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    good = make_mp4(duration=1.0, filler=b"good-output")
    digest = sha256_bytes(good)
    init = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": "out.mp4", "size_bytes": len(good), "sha256": digest},
        headers=headers,
    ).json()["upload"]
    tampered = bytearray(good)
    tampered[-1] ^= 0xFF
    client.put(f"/api/jobs/{job_id}/output/{init['upload_id']}/chunks/0", content=bytes(tampered), headers=headers)
    bad_finalize = client.post(f"/api/jobs/{job_id}/output/{init['upload_id']}/finalize", headers=headers)
    assert bad_finalize.status_code == 422
    assert bad_finalize.json()["error"]["code"] == "CHECKSUM_MISMATCH"
    # The job is still active and the worker can restart the upload.
    assert client.get(f"/api/jobs/{job_id}").json()["state"] == "uploading"
    restart = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": "out.mp4", "size_bytes": len(good), "sha256": digest, "restart": True},
        headers=headers,
    )
    assert restart.status_code == 200
    fresh = restart.json()["upload"]
    assert fresh["received_chunks"] == 0
    _upload_output_chunks(client, job_id, headers, good, upload_id=fresh["upload_id"])
    assert client.post(f"/api/jobs/{job_id}/output/{fresh['upload_id']}/finalize", headers=headers).status_code == 200
    done = client.post(f"/api/jobs/{job_id}/complete", json={"output_upload_id": fresh["upload_id"]}, headers=headers)
    assert done.status_code == 200
    assert done.json()["state"] == "completed"
    assert client.get(f"/api/jobs/{job_id}/output").content == good


def test_non_mp4_output_is_rejected(client):
    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    garbage = b"<html><body>not a video</body></html>" + b"x" * 64
    upload = _upload_output_chunks(client, job_id, headers, garbage)
    rejected = client.post(f"/api/jobs/{job_id}/output/{upload['upload_id']}/finalize", headers=headers)
    assert rejected.status_code == 422
    assert rejected.json()["error"]["code"].startswith("MP4_")
    assert client.get(f"/api/jobs/{job_id}").json()["state"] == "uploading"
    complete = client.post(f"/api/jobs/{job_id}/complete", json={"output_upload_id": upload["upload_id"]}, headers=headers)
    assert complete.status_code >= 409
    assert client.get(f"/api/jobs/{job_id}").json()["state"] != "completed"


def test_truncated_output_is_rejected(client):
    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    truncated = make_mp4(duration=1.0, filler=b"abcdef")[: 40]
    upload = _upload_output_chunks(client, job_id, headers, truncated)
    rejected = client.post(f"/api/jobs/{job_id}/output/{upload['upload_id']}/finalize", headers=headers)
    assert rejected.status_code == 422
    assert rejected.json()["error"]["code"] in ("MP4_TRUNCATED", "MP4_MISSING_MOOV", "MP4_MISSING_MDAT")


def test_output_upload_incomplete_finalize_and_out_of_order_resume(client):
    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    data = make_mp4(duration=1.0, filler=bytes(range(256)) * 20)  # ~5 KB -> several 1 KiB chunks
    digest = sha256_bytes(data)
    init = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": "out.mp4", "size_bytes": len(data), "sha256": digest},
        headers=headers,
    ).json()["upload"]
    upload_id = init["upload_id"]
    assert init["chunk_count"] >= 4
    # Send the last chunk first, skip the middle.
    chunk_size = init["chunk_size"]
    last = init["chunk_count"] - 1
    client.put(f"/api/jobs/{job_id}/output/{upload_id}/chunks/{last}", content=data[last * chunk_size :], headers=headers)
    client.put(f"/api/jobs/{job_id}/output/{upload_id}/chunks/0", content=data[:chunk_size], headers=headers)
    status = client.get(f"/api/jobs/{job_id}/output/{upload_id}", headers=headers).json()["upload"]
    assert status["received_chunks"] == 2
    assert status["missing_ranges"] == [{"start": 1, "end": last - 1}]
    premature = client.post(f"/api/jobs/{job_id}/output/{upload_id}/finalize", headers=headers)
    assert premature.status_code == 409
    assert premature.json()["error"]["code"] == "UPLOAD_INCOMPLETE"
    # Re-sending a chunk is idempotent.
    assert client.put(f"/api/jobs/{job_id}/output/{upload_id}/chunks/0", content=data[:chunk_size], headers=headers).status_code == 200
    for index in range(1, last):
        response = client.put(
            f"/api/jobs/{job_id}/output/{upload_id}/chunks/{index}",
            content=data[index * chunk_size : (index + 1) * chunk_size],
            headers=headers,
        )
        assert response.status_code == 200
    # Complete auto-finalises when every chunk is present.
    done = client.post(f"/api/jobs/{job_id}/complete", json={"output_upload_id": upload_id}, headers=headers)
    assert done.status_code == 200
    assert done.json()["state"] == "completed"


def test_output_chunk_validation(client):
    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    data = make_mp4(duration=1.0, filler=b"chunk-check")
    init = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": "out.mp4", "size_bytes": len(data), "sha256": sha256_bytes(data)},
        headers=headers,
    ).json()["upload"]
    wrong = client.put(f"/api/jobs/{job_id}/output/{init['upload_id']}/chunks/0", content=data[:-1], headers=headers)
    assert wrong.status_code == 400
    assert wrong.json()["error"]["code"] == "CHUNK_SIZE_MISMATCH"
    too_big = client.put(f"/api/jobs/{job_id}/output/{init['upload_id']}/chunks/0", content=b"x" * 5000, headers=headers)
    assert too_big.status_code == 413
    outside = client.put(f"/api/jobs/{job_id}/output/{init['upload_id']}/chunks/99", content=data, headers=headers)
    assert outside.status_code == 416


def test_output_upload_rejects_other_workers_and_bad_outputs(client, settings_factory):
    from rendernode.api.app import create_app

    worker, payload, headers = _started_job(client)
    job_id = payload["id"]
    other = pair_worker(client, "Other")
    register_worker(client, other)
    data = make_mp4(duration=1.0, filler=b"other")
    denied = client.post(
        f"/api/jobs/{job_id}/output",
        json={"filename": "out.mp4", "size_bytes": len(data), "sha256": sha256_bytes(data)},
        headers=other["headers"],
    )
    assert denied.status_code == 410 or denied.status_code == 409

    # Output larger than max_output_bytes is refused before any data is sent.
    app = create_app(settings_factory(max_output_bytes=100))
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as small:
        upload = upload_input(small, INPUT)
        assert _submit(small, upload["upload_id"]).status_code == 201
        w = pair_worker(small, "Small")
        register_worker(small, w)
        p = claim(small, w)
        h = lease_headers(w, p)
        small.post(f"/api/jobs/{p['id']}/ack", headers=h)
        too_large = small.post(
            f"/api/jobs/{p['id']}/output",
            json={"filename": "out.mp4", "size_bytes": 200, "sha256": "a" * 64},
            headers=h,
        )
        assert too_large.status_code == 413
        assert too_large.json()["error"]["code"] == "OUTPUT_TOO_LARGE"


def test_input_upload_validation_and_rejection(client):
    not_video = b"this is definitely not an mp4 file" * 20
    response = client.post(
        "/api/uploads/inputs",
        json={"filename": "../evil name.mp4", "size_bytes": len(not_video), "sha256": sha256_bytes(not_video)},
    )
    upload = response.json()["upload"]
    assert upload["filename"] == "evil_name.mp4"
    client.put(f"/api/uploads/{upload['upload_id']}/chunks/0", content=not_video[:1024])
    client.put(f"/api/uploads/{upload['upload_id']}/chunks/1", content=not_video[1024:])
    finalize = client.post(f"/api/uploads/{upload['upload_id']}/finalize")
    assert finalize.status_code == 422
    assert finalize.json()["error"]["code"].startswith("MP4_")
    status = client.get(f"/api/uploads/{upload['upload_id']}").json()["upload"]
    assert status["state"] == "failed"
    # A failed upload cannot be used to submit a job.
    job = _submit(client, upload["upload_id"])
    assert job.status_code in (409, 422)

    # Wrong declared hash is caught at finalize.
    good = make_mp4()
    wrong_hash = "0" * 64
    response = client.post(
        "/api/uploads/inputs",
        json={"filename": "clip.mp4", "size_bytes": len(good), "sha256": wrong_hash},
    )
    up = response.json()["upload"]
    for index in range(up["chunk_count"]):
        client.put(f"/api/uploads/{up['upload_id']}/chunks/{index}", content=good[index * 1024 : (index + 1) * 1024])
    mismatch = client.post(f"/api/uploads/{up['upload_id']}/finalize")
    assert mismatch.status_code == 422
    assert mismatch.json()["error"]["code"] == "CHECKSUM_MISMATCH"


def test_input_upload_input_too_large(settings_factory):
    from rendernode.api.app import create_app

    app = create_app(settings_factory(max_input_bytes=100))
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as small:
        response = small.post(
            "/api/uploads/inputs",
            json={"filename": "clip.mp4", "size_bytes": 200, "sha256": "a" * 64},
        )
        assert response.status_code == 413


def test_job_create_validation_rules(client):
    upload_id = upload_input(client, INPUT)["upload_id"]
    # Copy cannot change resolution or fps.
    assert _submit(client, upload_id, codec="copy", quality=None, resolution="720p", job_type="transcode").status_code == 422
    assert _submit(client, upload_id, codec="copy", quality=None, resolution="source", fps=30, job_type="transcode").status_code == 422
    # Copy without changes is valid.
    ok_copy = _submit(client, upload_id, codec="copy", quality=None, resolution="source", fps="source", job_type="transcode", require_hardware=False)
    assert ok_copy.status_code == 201, ok_copy.text
    assert ok_copy.json()["codec"] == "copy"
    # job_type/codec mismatch.
    mismatch = _submit(client, upload_id, codec="h264", job_type="hevc")
    assert mismatch.status_code == 422 and mismatch.json()["error"]["code"] == "CODEC_MISMATCH"
    # Invalid resolution/fps/upload id.
    assert _submit(client, upload_id, resolution="999p").json()["error"]["code"] == "INVALID_RESOLUTION"
    assert _submit(client, upload_id, resolution="1921x1080").json()["error"]["code"] == "INVALID_RESOLUTION"
    assert _submit(client, upload_id, fps=500).status_code == 422
    assert _submit(client, "doesnotexist12345").json()["error"]["code"] == "INPUT_NOT_FOUND"
    # Quality defaults to medium when neither quality nor bitrate is given.
    default = _submit(client, upload_id, quality=None)
    assert default.status_code == 201
    assert default.json()["quality"] == "medium"
    # Metadata larger than 16 KiB is rejected.
    assert _submit(client, upload_id, metadata={"blob": "x" * 20000}).status_code == 422
    # Both input sources at once is rejected.
    both = client.post(
        "/api/jobs",
        json={"input_upload_id": upload_id, "input_path": "/etc/passwd", "codec": "h264"},
    )
    assert both.status_code == 422


def test_unfinalized_input_cannot_be_used(client):
    data = make_mp4()
    init = client.post(
        "/api/uploads/inputs",
        json={"filename": "x.mp4", "size_bytes": len(data), "sha256": sha256_bytes(data)},
    ).json()["upload"]
    job = _submit(client, init["upload_id"])
    assert job.status_code == 409
    assert job.json()["error"]["code"] == "INPUT_NOT_READY"


def test_local_input_is_disabled_by_default(client, tmp_path):
    local = tmp_path / "local.mp4"
    local.write_bytes(INPUT)
    response = client.post("/api/jobs", json={"input_path": str(local), "codec": "h264", "quality": "high"})
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "LOCAL_INPUT_DISABLED"


def test_local_input_works_when_enabled_and_paths_are_contained(settings_factory, tmp_path):
    from rendernode.api.app import create_app

    settings = settings_factory(allow_local_input=True, allowed_input_roots=(tmp_path,))
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as server:
        inside = tmp_path / "inside.mp4"
        inside.write_bytes(INPUT)
        created = server.post("/api/jobs", json={"input_path": str(inside), "codec": "h264", "quality": "high"})
        assert created.status_code == 201, created.text
        job = created.json()
        assert job["input"]["name"] == "inside.mp4"
        assert job["input"]["size_bytes"] == len(INPUT)
        outside = tmp_path.parent / "outside.mp4"
        outside.write_bytes(INPUT)
        denied = server.post("/api/jobs", json={"input_path": str(outside), "codec": "h264"})
        assert denied.status_code == 422
        assert denied.json()["error"]["code"] == "PATH_NOT_ALLOWED"
        missing = server.post("/api/jobs", json={"input_path": str(tmp_path / "nope.mp4"), "codec": "h264"})
        assert missing.status_code == 422
        # A worker can still download the local input through the protocol.
        worker = pair_worker(server)
        register_worker(server, worker)
        payload = claim(server, worker)
        headers = lease_headers(worker, payload)
        downloaded = server.get(payload["input"]["url"], headers=headers)
        assert downloaded.status_code == 200
        assert downloaded.content == INPUT


def test_output_download_range_and_errors(client):
    upload = upload_input(client, INPUT)
    _submit(client, upload["upload_id"])
    worker = pair_worker(client)
    register_worker(client, worker)
    completed = run_worker_job(client, worker)
    expected = make_mp4(duration=1.0, filler=b"encoded:" + completed["id"].encode())
    ranged = client.get(f"/api/jobs/{completed['id']}/output", headers={"Range": "bytes=4-11"})
    assert ranged.status_code == 206
    assert ranged.content == expected[4:12]
    assert ranged.headers["accept-ranges"] == "bytes"
    bad_range = client.get(f"/api/jobs/{completed['id']}/output", headers={"Range": "bytes=999999-"})
    assert bad_range.status_code == 416
    assert client.get("/api/jobs/unknown/output").status_code == 404


def test_output_retention_expires_artifacts(client, app):
    upload = upload_input(client, INPUT)
    _submit(client, upload["upload_id"])
    worker = pair_worker(client)
    register_worker(client, worker)
    completed = run_worker_job(client, worker)
    jobs = app.state.jobs
    assert client.get(f"/api/jobs/{completed['id']}/output").status_code == 200
    future = time.time() + app.state.settings.output_retention_seconds + 60
    counts = jobs.sweep(now_ts=future)
    assert counts["outputs"] >= 1
    expired = client.get(f"/api/jobs/{completed['id']}/output")
    assert expired.status_code == 410
    assert expired.json()["error"]["code"] == "OUTPUT_EXPIRED"
    view = client.get(f"/api/jobs/{completed['id']}").json()
    assert view["state"] == "completed"
    assert view["output"]["available"] is False


def test_stale_uploads_are_swept(client, app):
    data = make_mp4()
    init = client.post(
        "/api/uploads/inputs",
        json={"filename": "stale.mp4", "size_bytes": len(data), "sha256": sha256_bytes(data)},
    ).json()["upload"]
    future = time.time() + app.state.settings.upload_stale_seconds + 60
    counts = app.state.jobs.sweep(now_ts=future)
    assert counts["uploads"] >= 1
    assert client.get(f"/api/uploads/{init['upload_id']}").status_code == 404


def test_storage_paths_never_exposed(client):
    upload = upload_input(client, INPUT)
    job = _submit(client, upload["upload_id"]).json()
    serialized = str(job)
    assert str(client.app.state.settings.data_dir) not in serialized
    assert "uploads" not in job["input"]["name"]
