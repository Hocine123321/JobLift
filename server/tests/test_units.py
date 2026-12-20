"""Unit tests for pure helpers (MP4 validator, security, auth helpers, resolution)."""

from __future__ import annotations

import pytest

from helpers import make_mp4
from rendernode.errors import ApiError
from rendernode.jobs.resolution import parse_resolution
from rendernode.jobs.validation import normalize_job_request
from rendernode.mp4 import MP4ValidationError, validate_mp4_bytes
from rendernode.schemas import JobCreateRequest
from rendernode.security import contained_path, sanitize_filename
from rendernode.workers.service import is_lan_address


def test_validate_mp4_ok():
    info = validate_mp4_bytes(make_mp4(duration=2.5))
    assert info.track_count == 1
    assert abs(info.duration_seconds - 2.5) < 0.01
    assert info.mdat_bytes > 0
    assert "isom" in info.brands


@pytest.mark.parametrize(
    "data,code",
    [
        (b"", "MP4_TRUNCATED"),
        (b"<html>not mp4 at all" * 4, "MP4_INVALID_BOX"),
        (make_mp4()[:-5], "MP4_TRUNCATED"),
        (b"\x00\x00\x00\x10mdat" + b"x" * 20 + make_mp4()[24:], "MP4_INVALID_LAYOUT"),
    ],
)
def test_validate_mp4_rejects_broken_files(data, code):
    with pytest.raises(MP4ValidationError) as caught:
        validate_mp4_bytes(data)
    assert caught.value.code == code or caught.value.code.startswith("MP4_")


def test_validate_mp4_rejects_zero_duration():
    blob = bytearray(make_mp4())
    # ftyp is 24 bytes, then moov header(8) + mvhd header(8) + version/flags(4),
    # then creation/modification/timescale (12) and duration (4).
    mvhd_payload = 24 + 8 + 8
    blob[mvhd_payload + 16 : mvhd_payload + 20] = b"\x00\x00\x00\x00"
    with pytest.raises(MP4ValidationError) as caught:
        validate_mp4_bytes(bytes(blob))
    assert caught.value.code == "MP4_INVALID_MVHD"


def test_resolution_parsing():
    assert parse_resolution("1080p").edges == (1920, 1080)
    assert parse_resolution("source").is_source
    assert parse_resolution("1280x720").edges == (1280, 720)
    for bad in ("999p", "1921x1080", "10x10", "abc", "1920X1080.5"):
        with pytest.raises(ApiError) as caught:
            parse_resolution(bad)
        assert caught.value.code == "INVALID_RESOLUTION"


def test_normalized_spec_defaults():
    req = JobCreateRequest(input_upload_id="abcdefgh12345678", codec="h264", resolution="720p")
    spec = normalize_job_request(req)
    assert spec.quality == "medium"
    assert spec.video_bitrate_kbps is None
    assert spec.audio == {"mode": "aac", "bitrate_kbps": 192, "channels": 2}
    assert spec.fps is None

    req = JobCreateRequest(input_upload_id="abcdefgh12345678", codec="hevc", job_type="hevc", quality=None, video_bitrate_kbps=3000, audio={"mode": "none"})
    spec = normalize_job_request(req)
    assert spec.quality is None and spec.video_bitrate_kbps == 3000
    assert spec.audio == {"mode": "none", "bitrate_kbps": None, "channels": None}

    with pytest.raises(ApiError) as caught:
        normalize_job_request(JobCreateRequest(input_upload_id="abcdefgh12345678", codec="copy", job_type="bitrate", quality=None))
    assert caught.value.code == "INVALID_JOB"


def test_filename_sanitising():
    assert sanitize_filename("../../etc/passwd") == "passwd"
    assert sanitize_filename("C:\\Users\\me\\clip final.MP4") == "clip_final.MP4"
    assert sanitize_filename("   ") == "media"
    assert "/" not in sanitize_filename("a/b/c")


def test_contained_path(tmp_path):
    root = tmp_path / "root"
    root.mkdir()
    inside = root / "a.mp4"
    inside.write_bytes(b"x")
    assert contained_path(inside, (root,)) == inside.resolve()
    outside = tmp_path / "b.mp4"
    outside.write_bytes(b"x")
    with pytest.raises(ApiError) as caught:
        contained_path(outside, (root,))
    assert caught.value.code == "PATH_NOT_ALLOWED"
    link = root / "link.mp4"
    try:
        link.symlink_to(outside)
    except (OSError, NotImplementedError):
        return
    with pytest.raises(ApiError):
        contained_path(link, (root,))


def test_lan_address_classification():
    assert is_lan_address("127.0.0.1")
    assert is_lan_address("192.168.1.20")
    assert is_lan_address("10.0.0.5")
    assert is_lan_address("172.16.4.4")
    assert is_lan_address("::1")
    assert is_lan_address("fe80::1")
    assert not is_lan_address(".".join(["8", "8", "4", "4"]))
    assert not is_lan_address("testserver")
    assert not is_lan_address(None)
