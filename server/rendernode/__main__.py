"""Command line entry point: ``python -m rendernode serve|pair|status|token``."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from .config import Settings
from .db import Database, now
from .discovery import lan_ipv4_addresses
from .serializers import server_info, worker_to_dict
from .workers.service import PairingService, WorkerService, get_server_id


def _settings_from_args(args: argparse.Namespace, *, with_roots: bool = False) -> Settings:
    overrides: dict[str, object] = {}
    if getattr(args, "host", None):
        overrides["host"] = args.host
    if getattr(args, "port", None):
        overrides["port"] = args.port
    if getattr(args, "name", None):
        overrides["server_name"] = args.name
    if getattr(args, "no_mdns", False):
        overrides["mdns_enabled"] = False
    if with_roots:
        if getattr(args, "allow_local_input", False):
            overrides["allow_local_input"] = True
        roots = getattr(args, "input_roots", None)
        if roots:
            overrides["allowed_input_roots"] = [Path(item).expanduser() for item in roots]
    data_dir = Path(args.data_dir).expanduser() if getattr(args, "data_dir", None) else None
    if data_dir is None:
        return Settings.from_env(**overrides)
    return Settings.build(data_dir, **overrides)


def cmd_serve(args: argparse.Namespace) -> int:
    from .api import run

    settings = _settings_from_args(args, with_roots=True)
    urls = [f"http://{ip}:{settings.port}" for ip in lan_ipv4_addresses()]
    print(f"RenderNode server '{settings.server_name}'")
    print(f"  data dir : {settings.data_dir}")
    print(f"  listening: http://{settings.host}:{settings.port}")
    for url in urls:
        print(f"  LAN URL  : {url}")
    if urls:
        print(f"  API docs : {urls[0]}/api/docs")
    print(f"  agent API token: {settings.api_token}  (file: {settings.api_token_file})")
    print("  pair an iPhone: python -m rendernode pair" + (f" --data-dir {settings.data_dir}" if args.data_dir else ""))
    print("  local input paths: " + ("enabled" if settings.allow_local_input else "disabled (use uploads)"))
    run(settings, host=settings.host, port=settings.port, log_level=args.log_level)
    return 0


def cmd_pair(args: argparse.Namespace) -> int:
    settings = _settings_from_args(args)
    db = Database(settings.db_path)
    db.initialize()
    pairing = PairingService(settings, db)
    code = pairing.create_code(args.ttl)
    print(f"Pairing code for {settings.server_name}: {code['code']}")
    print(f"  valid for {int(code['expires_in_seconds'] // 60)} min (expires {code['expires_at']})")
    for ip in lan_ipv4_addresses():
        print(f"  connect the iPhone to: http://{ip}:{settings.port}")
    print("  enter the code in JobLift -> Connection -> Pair")
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    settings = _settings_from_args(args)
    db = Database(settings.db_path)
    db.initialize()
    workers = WorkerService(settings, db)
    timestamp = now()
    payload = workers.status_payload(now_ts=timestamp)
    print(f"server: {payload['server']['name']} ({payload['server']['id']}) protocol {payload['server']['protocol_version']}")
    print(f"workers: {payload['summary']['online']} online, {payload['summary']['available']} available, {payload['summary']['total']} total")
    from .jobs.service import JobService
    from .storage.uploads import UploadStore

    jobs = JobService(settings, db, UploadStore(settings, db))
    views = jobs.public_jobs(jobs.list_jobs(limit=20))
    by_id = {view["id"]: view for view in views}
    for worker in payload["workers"]:
        current_id = worker["current_job_id"]
        current = by_id.get(current_id) if current_id else None
        current_text = (
            f"{current_id} ({current['stage']} {current['progress']:.0%})"
            if current is not None
            else str(current_id or "-")
        )
        battery = "?" if worker["battery_level"] is None else f"{worker['battery_level']:.0%}"
        print(
            f"  - {worker['name']} [{worker['availability']}] "
            f"{'online' if worker['online'] else 'offline'} "
            f"last_seen={worker['last_seen_at']} model={worker['model'] or '?'} "
            f"battery={battery} thermal={worker['thermal_state']} job={current_text}"
        )
    print(f"recent jobs: {len(views)}")
    for view in views:
        error = view["error"]
        error_text = f"{error['code']}: {error['message']}" if error else "-"
        print(
            f"  - {view['id']} [{view['state']}] {view['job_type']} {view['codec']} "
            f"{view['resolution']} attempts={view['attempts']}/{view['max_attempts']} "
            f"worker={view['worker_id'] or '-'} progress={view['progress']:.0%} "
            f"stage={view['stage']} error={error_text}"
        )
        if view["queue_reason"]:
            print(f"      waiting: {view['queue_reason']} ({view['waiting_for_capability']})")
        if view["served_url"]:
            print(f"      served: {view['served_url']}")
    return 0


def cmd_token(args: argparse.Namespace) -> int:
    settings = _settings_from_args(args)
    print(settings.api_token)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="rendernode", description="RenderNode PC server for iPhone encoding workers")
    sub = parser.add_subparsers(dest="command", required=True)

    def common(p: argparse.ArgumentParser) -> None:
        p.add_argument("--data-dir", help="server data directory (default ~/.rendernode or RENDERNODE_DATA_DIR)")
        p.add_argument("--port", type=int, help="TCP port (default 8765)")

    serve = sub.add_parser("serve", help="run the HTTP server")
    common(serve)
    serve.add_argument("--host", help="bind address (default 0.0.0.0, LAN only by design)")
    serve.add_argument("--name", help="server display name")
    serve.add_argument("--no-mdns", action="store_true", help="do not advertise via Bonjour")
    serve.add_argument("--allow-local-input", action="store_true", help="allow jobs that reference local files")
    serve.add_argument("--input-root", dest="input_roots", action="append", help="extra allowed input directory (repeatable)")
    serve.add_argument("--log-level", default="info")
    serve.set_defaults(func=cmd_serve)

    pair = sub.add_parser("pair", help="print a one-time pairing code for an iPhone")
    common(pair)
    pair.add_argument("--ttl", type=float, default=None, help="code lifetime in seconds (default 600)")
    pair.set_defaults(func=cmd_pair)

    status = sub.add_parser("status", help="show workers and recent jobs from the local data directory")
    common(status)
    status.set_defaults(func=cmd_status)

    token = sub.add_parser("token", help="print the agent API token")
    common(token)
    token.set_defaults(func=cmd_token)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args) or 0)


if __name__ == "__main__":
    sys.exit(main())
