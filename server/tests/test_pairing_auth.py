"""Pairing, worker auth and agent auth tests."""

from __future__ import annotations

from fastapi.testclient import TestClient

from conftest import AGENT_TOKEN
from helpers import PROTOCOL_VERSION, heartbeats, pair_worker, register_worker


def test_health_is_public(client):
    response = client.get("/api/health")
    assert response.status_code == 200
    body = response.json()
    assert body["status"] == "ok"
    assert body["protocol_version"] == PROTOCOL_VERSION
    assert "server_id" in body


def test_pairing_mints_worker_token_usable_for_registration(client):
    worker = pair_worker(client)
    assert len(worker["token"]) >= 32
    registered = register_worker(client, worker)
    assert registered["worker"]["id"] == worker["worker_id"]
    assert registered["worker"]["online"] is True
    assert registered["worker"]["availability"] == "idle"
    assert registered["server"]["protocol_version"] == PROTOCOL_VERSION
    # The token itself must never be echoed back by status endpoints.
    status = client.get("/api/workers/status").json()
    assert "token" not in str(status)


def test_pair_code_is_single_use(client):
    code = client.post("/api/pair/codes", json={}).json()["code"]
    body = {"code": code, "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION}
    first = client.post("/api/pair/complete", json=body)
    assert first.status_code == 200
    second = client.post("/api/pair/complete", json=body)
    assert second.status_code == 409
    assert second.json()["error"]["code"] == "INVALID_PAIR_CODE"


def test_expired_pair_code_is_rejected(settings_factory):
    from rendernode.api.app import create_app

    settings = settings_factory(pair_code_ttl_seconds=0.05)
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as client:
        import time

        code = client.post("/api/pair/codes", json={"ttl_seconds": 0.05}).json()["code"]
        time.sleep(0.1)
        response = client.post(
            "/api/pair/complete",
            json={"code": code, "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION},
        )
        assert response.status_code == 409
        assert response.json()["error"]["code"] == "INVALID_PAIR_CODE"


def test_pairing_rate_limit_blocks_after_repeated_failures(settings_factory):
    from rendernode.api.app import create_app

    settings = settings_factory(pair_rate_limit=3, pair_rate_window_seconds=60.0)
    app = create_app(settings)
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as client:
        client.post("/api/pair/codes", json={})
        body = {"code": "000000", "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION}
        codes = [client.post("/api/pair/complete", json=body).status_code for _ in range(5)]
        assert codes[0] == 409
        assert 429 in codes
        limited = client.post("/api/pair/complete", json=body)
        assert limited.status_code == 429
        assert limited.json()["error"]["code"] == "PAIR_RATE_LIMITED"


def test_pairing_rejects_non_lan_callers(app):
    public_ip = ".".join(["8", "8", "8", "8"])
    with TestClient(app, client=(public_ip, 40000)) as stranger:
        response = stranger.post(
            "/api/pair/complete",
            json={"code": "123456", "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION},
        )
        assert response.status_code == 403
        assert response.json()["error"]["code"] == "LAN_ONLY"


def test_pairing_protocol_mismatch(client):
    code = client.post("/api/pair/codes", json={}).json()["code"]
    response = client.post(
        "/api/pair/complete",
        json={"code": code, "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION + 1},
    )
    assert response.status_code == 426
    assert response.json()["error"]["code"] == "PROTOCOL_MISMATCH"


def test_pairing_code_must_be_six_digits(client):
    response = client.post(
        "/api/pair/complete",
        json={"code": "abc123", "worker_name": "Phone", "model": "", "os_version": "", "app_version": "", "protocol_version": PROTOCOL_VERSION},
    )
    assert response.status_code == 422


def test_worker_endpoints_require_worker_token(client):
    response = client.get("/api/jobs/nope/input")
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "WORKER_UNAUTHORIZED"
    response = client.post("/api/jobs/next", json={"wait_seconds": 0})
    assert response.status_code == 401
    response = client.post("/api/jobs/next", json={"wait_seconds": 0}, headers={"Authorization": f"Bearer {AGENT_TOKEN}"})
    assert response.status_code == 401


def test_agent_endpoints_require_token_from_remote_callers(remote_client):
    assert remote_client.get("/api/health").status_code == 200
    denied = remote_client.get("/api/workers/status")
    assert denied.status_code == 401
    assert denied.json()["error"]["code"] == "UNAUTHORIZED"
    allowed = remote_client.get("/api/workers/status", headers={"Authorization": f"Bearer {AGENT_TOKEN}"})
    assert allowed.status_code == 200
    wrong = remote_client.get("/api/workers/status", headers={"Authorization": "Bearer wrong-token-value-123456"})
    assert wrong.status_code == 401
    denied_pair = remote_client.post("/api/pair/codes", json={})
    assert denied_pair.status_code == 401


def test_worker_token_cannot_call_agent_only_endpoints(client):
    worker = pair_worker(client)
    response = client.post("/api/pair/codes", json={}, headers=worker["headers"])
    assert response.status_code == 401
    response = client.get("/api/jobs/someid/wait", headers=worker["headers"])
    assert response.status_code == 401


def test_heartbeat_keeps_worker_online_and_reports_lease(client):
    worker = pair_worker(client)
    register_worker(client, worker)
    result = heartbeats(client, worker)
    assert result["lease"]["lease_valid"] is None
    status = client.get("/api/workers/status").json()
    assert status["summary"]["online"] == 1
    assert status["summary"]["available"] == 1


def test_register_validates_worker_name(client):
    worker = pair_worker(client)
    response = client.post(
        "/api/workers/register",
        json={"name": "   ", "protocol_version": PROTOCOL_VERSION},
        headers=worker["headers"],
    )
    assert response.status_code == 422


def test_loopback_agent_trust_requires_a_local_host_header(app):
    with TestClient(app, base_url="http://rebind.example", client=("127.0.0.1", 50000)) as rebinding:
        denied = rebinding.get("/api/workers/status")
        assert denied.status_code == 401
        assert "Host header" in denied.json()["error"]["message"]
        allowed = rebinding.get(
            "/api/workers/status", headers={"Authorization": f"Bearer {AGENT_TOKEN}"}
        )
        assert allowed.status_code == 200
    with TestClient(app, base_url="http://localhost:8765", client=("127.0.0.1", 50000)) as named:
        assert named.get("/api/workers/status").status_code == 200
    with TestClient(app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)) as local:
        assert local.get("/api/workers/status").status_code == 200


def test_openapi_schema_is_available(client):
    for path in ("/openapi.json", "/api/openapi.json"):
        response = client.get(path)
        assert response.status_code == 200, path
        schema = response.json()
        assert "/api/jobs" in schema["paths"]
        assert "/api/jobs/{job_id}/events" in schema["paths"]
