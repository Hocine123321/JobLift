"""Server configuration and storage layout."""

from __future__ import annotations

import os
import secrets
import socket
from dataclasses import dataclass
from pathlib import Path

APP_VERSION = "0.10.0"
PROTOCOL_VERSION = 1
DEFAULT_PORT = 8765
DEFAULT_CHUNK_SIZE = 4 * 1024 * 1024
DEFAULT_MAX_BYTES = 50 * 1024 * 1024 * 1024  # 50 GiB

_TRUTHY = {"1", "true", "yes", "on"}
_FALSY = {"0", "false", "no", "off"}


def _env_bool(name: str, default: bool) -> bool:
    value = os.environ.get(name)
    if value is None:
        return default
    lowered = value.strip().lower()
    if lowered in _TRUTHY:
        return True
    if lowered in _FALSY:
        return False
    raise ValueError(f"{name} must be a boolean, got {value!r}")


def _env_int(name: str, default: int, *, minimum: int = 0) -> int:
    value = os.environ.get(name)
    if value is None:
        return default
    try:
        parsed = int(value)
    except ValueError as exc:
        raise ValueError(f"{name} must be an integer, got {value!r}") from exc
    if parsed < minimum:
        raise ValueError(f"{name} must be >= {minimum}")
    return parsed


def _split_roots(value: str | None) -> tuple[Path, ...]:
    if not value:
        return ()
    return tuple(Path(part).expanduser().resolve() for part in value.split(os.pathsep) if part)


def default_data_dir() -> Path:
    return Path(os.environ.get("RENDERNODE_DATA_DIR", "~/.rendernode")).expanduser()


@dataclass(frozen=True)
class Settings:
    """Immutable runtime settings.

    The server is LAN-first: binding to ``0.0.0.0`` makes it reachable from the
    local network, but nothing here opens a public tunnel or router port.
    """

    data_dir: Path
    api_token: str
    host: str = "0.0.0.0"
    port: int = DEFAULT_PORT
    server_name: str = "RenderNode"
    allowed_input_roots: tuple[Path, ...] = ()
    allow_local_input: bool = False
    lease_seconds: float = 60.0
    offline_after_seconds: float = 25.0
    sweeper_interval_seconds: float = 5.0
    chunk_size: int = DEFAULT_CHUNK_SIZE
    max_input_bytes: int = DEFAULT_MAX_BYTES
    max_output_bytes: int = DEFAULT_MAX_BYTES
    max_upload_bytes: int = DEFAULT_MAX_BYTES
    pair_code_ttl_seconds: float = 600.0
    pair_rate_limit: int = 10
    pair_rate_window_seconds: float = 60.0
    mdns_enabled: bool = True
    protocol_version: int = PROTOCOL_VERSION
    version: str = APP_VERSION
    output_retention_seconds: float = 7 * 24 * 3600.0
    upload_stale_seconds: float = 24 * 3600.0
    long_poll_max_seconds: float = 25.0

    @property
    def db_path(self) -> Path:
        return self.data_dir / "rendernode.sqlite3"

    @property
    def uploads_dir(self) -> Path:
        return self.data_dir / "uploads"

    @property
    def outputs_dir(self) -> Path:
        return self.data_dir / "outputs"

    @property
    def tmp_dir(self) -> Path:
        return self.data_dir / "tmp"

    @property
    def api_token_file(self) -> Path:
        return self.data_dir / "api_token"

    def ensure_directories(self) -> None:
        self.data_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        for directory in (self.uploads_dir, self.outputs_dir, self.tmp_dir):
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)

    @classmethod
    def build(cls, data_dir: str | Path, **overrides: object) -> "Settings":
        """Create settings, generating the PC API token when needed."""

        root = Path(data_dir).expanduser().resolve()
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        token_file = root / "api_token"

        token = overrides.pop("api_token", None)
        if token is None:
            env_token = os.environ.get("RENDERNODE_API_TOKEN")
            if env_token:
                token = env_token.strip()
            elif token_file.exists():
                token = token_file.read_text(encoding="utf-8").strip()
            else:
                token = secrets.token_urlsafe(32)
                token_file.write_text(token + "\n", encoding="utf-8")
                try:
                    token_file.chmod(0o600)
                except OSError:
                    pass
        if not isinstance(token, str) or len(token) < 16:
            raise ValueError("api_token must be at least 16 characters")
        if token_file.exists():
            try:
                token_file.chmod(0o600)
            except OSError:
                pass

        roots = overrides.pop("allowed_input_roots", None)
        local_input = bool(overrides.pop("allow_local_input", False))
        if roots is None:
            roots_tuple: tuple[Path, ...] = (root,)
            if local_input:
                roots_tuple += (Path.cwd().resolve(),)
        else:
            roots_tuple = tuple(Path(item).expanduser().resolve() for item in roots)  # type: ignore[union-attr]
            if root not in roots_tuple:
                roots_tuple += (root,)

        values: dict[str, object] = {
            "data_dir": root,
            "api_token": token,
            "server_name": f"RenderNode on {socket.gethostname().split('.')[0] or 'PC'}",
            "allowed_input_roots": roots_tuple,
            "allow_local_input": local_input,
        }
        values.update(overrides)
        settings = cls(**values)  # type: ignore[arg-type]
        if settings.chunk_size < 1:
            raise ValueError("chunk_size must be positive")
        if settings.port < 1 or settings.port > 65535:
            raise ValueError("port must be between 1 and 65535")
        if settings.lease_seconds <= 0:
            raise ValueError("lease_seconds must be positive")
        settings.ensure_directories()
        return settings

    @classmethod
    def from_env(cls, **overrides: object) -> "Settings":
        data_dir = Path(os.environ.get("RENDERNODE_DATA_DIR", "~/.rendernode")).expanduser().resolve()
        local_input = _env_bool("RENDERNODE_ALLOW_LOCAL_INPUT", False)
        env_roots = _split_roots(os.environ.get("RENDERNODE_INPUT_ROOTS"))
        roots: tuple[Path, ...] = (data_dir,) + env_roots
        if local_input and Path.cwd().resolve() not in roots:
            roots += (Path.cwd().resolve(),)

        values: dict[str, object] = {
            "host": os.environ.get("RENDERNODE_HOST", "0.0.0.0"),
            "port": _env_int("RENDERNODE_PORT", DEFAULT_PORT, minimum=1),
            "server_name": os.environ.get("RENDERNODE_SERVER_NAME")
            or f"RenderNode on {socket.gethostname().split('.')[0] or 'PC'}",
            "allowed_input_roots": roots,
            "allow_local_input": local_input,
            "lease_seconds": float(os.environ.get("RENDERNODE_LEASE_SECONDS", "60")),
            "offline_after_seconds": float(os.environ.get("RENDERNODE_OFFLINE_AFTER_SECONDS", "25")),
            "chunk_size": _env_int("RENDERNODE_CHUNK_SIZE", DEFAULT_CHUNK_SIZE, minimum=1),
            "max_input_bytes": _env_int("RENDERNODE_MAX_INPUT_BYTES", DEFAULT_MAX_BYTES, minimum=1),
            "max_output_bytes": _env_int("RENDERNODE_MAX_OUTPUT_BYTES", DEFAULT_MAX_BYTES, minimum=1),
            "max_upload_bytes": _env_int("RENDERNODE_MAX_UPLOAD_BYTES", DEFAULT_MAX_BYTES, minimum=1),
            "mdns_enabled": _env_bool("RENDERNODE_MDNS", True),
            "output_retention_seconds": float(
                os.environ.get("RENDERNODE_OUTPUT_RETENTION_SECONDS", str(7 * 24 * 3600))
            ),
            "upload_stale_seconds": float(
                os.environ.get("RENDERNODE_UPLOAD_STALE_SECONDS", str(24 * 3600))
            ),
        }
        values.update(overrides)
        return cls.build(data_dir, **values)

    def safe_summary(self) -> dict[str, object]:
        """Settings safe to log; never includes the API token."""

        return {
            "data_dir": str(self.data_dir),
            "host": self.host,
            "port": self.port,
            "server_name": self.server_name,
            "allow_local_input": self.allow_local_input,
            "input_roots": [str(root) for root in self.allowed_input_roots],
            "lease_seconds": self.lease_seconds,
            "chunk_size": self.chunk_size,
            "mdns_enabled": self.mdns_enabled,
        }
