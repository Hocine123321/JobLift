#!/usr/bin/env python3
"""Submit a video to an iPhone worker and wait for the encoded result.

Usage:
    python examples/delegate.py video.mp4 --server http://192.168.1.100:8765 \
        --codec hevc --resolution 1080p --quality high [--out encoded.mp4] [--no-fallback]
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from rendernode import RenderNodeClient, RenderNodeError, RenderNodeJobError  # noqa: E402


def local_fallback(input_file: Path, output_file: Path | None = None, codec: str = "h264", **_: object) -> Path:
    """Example local encoder. Replace with your own render pipeline."""

    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError("ffmpeg is not installed; supply your own fallback callable")
    out = output_file or input_file.with_name(input_file.stem + f".local.{codec}.mp4")
    if input_file.resolve() == out.resolve():
        raise RuntimeError("fallback output would overwrite the input")
    subprocess.run(
        [ffmpeg, "-y", "-i", str(input_file), "-c:v", "libx265" if codec == "hevc" else "libx264", "-preset", "fast", "-c:a", "aac", str(out)],
        check=True,
    )
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("input", type=Path)
    parser.add_argument("--server", default="http://127.0.0.1:8765")
    parser.add_argument("--codec", default="h264", choices=["h264", "hevc", "copy"])
    parser.add_argument("--resolution", default="source")
    parser.add_argument("--quality", default="high", choices=["low", "medium", "high"])
    parser.add_argument("--fps", default="source")
    parser.add_argument("--priority", type=int, default=0)
    parser.add_argument("--out", type=Path, default=None)
    parser.add_argument("--worker-wait", type=float, default=30.0)
    parser.add_argument("--timeout", type=float, default=None)
    parser.add_argument("--no-fallback", action="store_true")
    args = parser.parse_args()

    client = RenderNodeClient(args.server)
    last = {"signature": None}

    def on_progress(job) -> None:
        signature = (job.state, job.stage, round(job.progress, 2))
        if signature != last["signature"]:
            last["signature"] = signature
            print(f"[{job.state}] stage={job.stage} progress={job.progress:.0%} speed={job.speed or '-'} eta={job.eta_seconds}")

    try:
        worker = client.wait_for_worker(timeout=args.worker_wait)
        if worker is None and args.no_fallback:
            print("no iPhone worker is available", file=sys.stderr)
            return 2
        if worker is None:
            print(f"no iPhone worker after {args.worker_wait:.0f}s, encoding locally")
            out = local_fallback(args.input, args.out, codec=args.codec)
            print(f"local output: {out}")
            return 0
        print(f"delegating to {worker.name} ({worker.id})")
        job = client.submit(
            input_file=args.input,
            codec=args.codec,
            resolution=args.resolution,
            fps=args.fps,
            quality=None if args.codec == "copy" else args.quality,
            priority=args.priority,
        )
        print(f"job {job.id} queued")
        result = client.wait(job.id, timeout=args.timeout, on_progress=on_progress, dest=args.out)
        print(f"encoded on iPhone {result.worker_id}: {result.output_file} ({result.size_bytes} bytes, sha256 {result.sha256})")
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
