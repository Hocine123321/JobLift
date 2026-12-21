"""Shared fixtures for the RenderNode server tests."""

from __future__ import annotations

import socket
import threading
import time
from pathlib import Path

import pytest
import uvicorn
from fastapi.testclient import TestClient

from rendernode.api.app import create_app
from rendernode.config import Settings

AGENT_TOKEN = "test-agent-token-0123456789abcdef"


def _make_settings(tmp_path: Path, **overrides: object) -> Settings:
    defaults: dict[str, object] = {
        "api_token": AGENT_TOKEN,
        "mdns_enabled": False,
        "chunk_size": 1024,
        "lease_seconds": 5.0,
        "offline_after_seconds": 2.0,
        "server_name": "Test PC",
        "sweeper_interval_seconds": 0.2,
        "pair_rate_limit": 50,
        "allowed_input_roots": (tmp_path,),
        "allow_local_input": False,
    }
    defaults.update(overrides)
    return Settings.build(tmp_path / "data", **defaults)


@pytest.fixture
def settings_factory(tmp_path: Path):
    def factory(**overrides: object) -> Settings:
        return _make_settings(tmp_path, **overrides)

    return factory


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return _make_settings(tmp_path)


@pytest.fixture
def app(settings: Settings):
    return create_app(settings)


@pytest.fixture
def client(app):
    # 127.0.0.1 makes the caller "loopback", which the server trusts as the agent
    # when the Host header is also local.
    with TestClient(
        app, base_url="http://127.0.0.1:8765", client=("127.0.0.1", 50000)
    ) as test_client:
        yield test_client


@pytest.fixture
def remote_client(app):
    # A caller on a non-loopback address must present the agent token.
    with TestClient(app, client=("192.168.1.50", 50000)) as test_client:
        yield test_client


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


@pytest.fixture
def live_server(settings: Settings):
    """A real uvicorn server on 127.0.0.1 so the SDK exercises actual HTTP."""

    app = create_app(settings)
    port = _free_port()
    config = uvicorn.Config(app, host="127.0.0.1", port=port, log_level="warning", lifespan="on")
    server = uvicorn.Server(config)
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()
    deadline = time.monotonic() + 10
    while not server.started:
        if time.monotonic() > deadline:
            raise RuntimeError("uvicorn test server did not start")
        time.sleep(0.02)
    yield {"app": app, "url": f"http://127.0.0.1:{port}", "settings": settings, "port": port}
    server.should_exit = True
    thread.join(timeout=5)
