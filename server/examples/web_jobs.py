#!/usr/bin/env python3
"""Send web jobs (screenshot, local site server, live view) to an iPhone worker.

Usage:
    python examples/web_jobs.py shot https://example.com --server http://192.168.1.100:8765 \
        [--width 1280] [--height 800] [--scale 1] [--wait-ms 1500] [--full-page] \
        [--jpeg] [--quality 85] [--console] [--network] [--out shot.png]
    python examples/web_jobs.py view https://example.com --server ... [--out shots.zip]
    python examples/web_jobs.py serve site.zip --server ... [--seconds 600] [--port 0] \
        [--index index.html] [--token TOKEN] [--out access.json] [--watch 0]
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from rendernode import RenderNodeClient, RenderNodeError, RenderNodeJobError  # noqa: E402


def _print_served(client: RenderNodeClient, job) -> str:
    url = client.wait_for_served_url(job, timeout=60.0)
    print(f"serving on the iPhone: {url}")
    return url


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--timeout", type=float, default=None)
    sub = parser.add_subparsers(dest="command", required=True)

    shot = sub.add_parser("shot", help="capture a screenshot of a page")
    shot.add_argument("url")
    shot.add_argument("--width", type=int, default=1280)
    shot.add_argument("--height", type=int, default=800)
    shot.add_argument("--scale", type=float, default=1.0)
    shot.add_argument("--wait-ms", type=int, default=1500)
    shot.add_argument("--full-page", action="store_true")
    shot.add_argument("--jpeg", action="store_true")
    shot.add_argument("--quality", type=int, default=None)
    shot.add_argument("--console", action="store_true", help="report page console messages")
    shot.add_argument("--network", action="store_true", help="report loaded resources")
    shot.add_argument("--out", type=Path, default=None)

    view = sub.add_parser("view", help="browse a page on the phone and capture screenshots")
    view.add_argument("url")
    view.add_argument("--out", type=Path, default=None)

    serve = sub.add_parser("serve", help="serve a zipped site from the phone over LAN HTTP")
    serve.add_argument("zip", type=Path)
    serve.add_argument("--seconds", type=int, default=600)
    serve.add_argument("--port", type=int, default=0)
    serve.add_argument("--index", default="index.html")
    serve.add_argument("--token", default=None, help="serve the site under /TOKEN/ and require it")
    serve.add_argument("--out", type=Path, default=None)
    serve.add_argument("--watch", type=float, default=0.0, help="keep the server up this many seconds, then stop")

    args = parser.parse_args()
    client = RenderNodeClient(args.server)
    try:
        if args.command == "shot":
            job = client.submit_web_shot(
                args.url,
                width=args.width,
                height=args.height,
                scale=args.scale,
                wait_ms=args.wait_ms,
                full_page=args.full_page,
                format="jpeg" if args.jpeg else "png",
                quality=args.quality if args.jpeg else None,
                capture_console=args.console,
                capture_network=args.network,
            )
            result = client.wait(job.id, timeout=args.timeout, dest=args.out)
            print(f"screenshot saved to {result.output_file} ({result.size_bytes} bytes, sha256 {result.sha256})")
            return 0
        if args.command == "view":
            job = client.submit_view(args.url)
            print(f"job {job.id} queued: open JobLift on the iPhone, browse, tap Capture, then Done")
            result = client.wait(job.id, timeout=args.timeout, dest=args.out)
            print(f"screenshot bundle saved to {result.output_file} ({result.size_bytes} bytes)")
            return 0
        job = client.submit_serve(
            args.zip,
            serve_seconds=args.seconds,
            port=args.port,
            index=args.index,
            token=args.token,
        )
        print(f"job {job.id} queued")
        _print_served(client, job)
        if args.watch > 0:
            print(f"keeping the server up for {args.watch:.0f}s; open the URL above on the PC")
            time.sleep(args.watch)
            client.stop_serve(job.id)
            result = client.wait(job.id, timeout=args.timeout, dest=args.out)
            print(f"access log saved to {result.output_file} ({result.size_bytes} bytes)")
            return 0
        result = client.wait(job.id, timeout=args.timeout, dest=args.out)
        print(f"access log saved to {result.output_file} ({result.size_bytes} bytes)")
        return 0
    except RenderNodeJobError as exc:
        print(f"job {exc.job_id} {exc.state}: {exc.error_code}: {exc.error_message}", file=sys.stderr)
        return 1
    except RenderNodeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    finally:
        client.close()


if __name__ == "__main__":
    sys.exit(main())
