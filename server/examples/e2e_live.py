#!/usr/bin/env python3
"""Live acceptance run: PC server -> iPhone worker -> encoded MP4 back on the PC.

Run this on the PC, in a second terminal, while:
  1. ``python -m rendernode serve`` is running,
  2. JobLift is open, paired and accepting jobs on the iPhone (same Wi-Fi).

    python examples/e2e_live.py sample.mp4 --server http://192.168.1.100:8765

The script prints a pairing code first if you want to pair from this terminal.
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from rendernode import RenderNodeClient, RenderNodeError, RenderNodeJobError  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("input", type=Path)
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--codec", default="h264", choices=["h264", "hevc"])
    parser.add_argument("--resolution", default="720p")
    parser.add_argument("--out", type=Path, default=Path("e2e-output.mp4"))
    parser.add_argument("--wait-for-worker", type=float, default=120.0)
    args = parser.parse_args()

    client = RenderNodeClient(args.server)
    try:
        print(f"server: {client.health()['server_name']}")
        print("uploading input...")
        started = time.monotonic()
        upload_id = client.upload_input(args.input)
        print(f"  uploaded {args.input.stat().st_size} bytes as {upload_id} in {time.monotonic() - started:.1f}s")
        job = client.submit(
            input_upload_id=upload_id,
            codec=args.codec,
            resolution=args.resolution,
            quality="high",
            metadata={"agent": "e2e_live"},
        )
        print(f"job {job.id} queued; waiting for an iPhone worker...")
        result = client.wait(
            job.id,
            timeout=args.wait_for_worker + 1800,
            on_progress=lambda j: print(f"  [{j.state}] {j.stage} {j.progress:.0%} speed={(j.speed or 0):.2f}x eta={j.eta_seconds or '-'}"),
            dest=args.out,
        )
        print(f"completed on worker {result.worker_id}: {result.output_file} ({result.size_bytes} bytes, sha256 {result.sha256})")
        return 0
    except RenderNodeJobError as exc:
        print(f"FAILED: job {exc.job_id} {exc.state}: {exc.error_code}: {exc.error_message}", file=sys.stderr)
        return 1
    except RenderNodeError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    finally:
        client.close()


if __name__ == "__main__":
    sys.exit(main())
