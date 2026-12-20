"""Server-side resolution helpers."""

from __future__ import annotations

from dataclasses import dataclass

from ..errors import ApiError

RESOLUTION_PRESETS: dict[str, tuple[int, int]] = {
    "480p": (854, 480),
    "720p": (1280, 720),
    "1080p": (1920, 1080),
    "1440p": (2560, 1440),
    "2160p": (3840, 2160),
}
MAX_DIMENSION = 7680
MIN_DIMENSION = 16


@dataclass(frozen=True)
class ResolutionSpec:
    raw: str
    preset: bool
    width: int | None = None
    height: int | None = None

    @property
    def is_source(self) -> bool:
        return self.raw == "source"

    @property
    def edges(self) -> tuple[int, int] | None:
        """Return ``(long_edge, short_edge)`` for a numeric target."""

        if self.is_source or self.width is None or self.height is None:
            return None
        return max(self.width, self.height), min(self.width, self.height)


def parse_resolution(value: str) -> ResolutionSpec:
    raw = value.strip().lower()
    if raw == "source":
        return ResolutionSpec(raw="source", preset=True)
    if raw.endswith("p") and raw[:-1].isdigit():
        # Accept 720p etc. only as named presets; arbitrary "123p" would be
        # ambiguous between a height and a width.
        if raw in RESOLUTION_PRESETS:
            width, height = RESOLUTION_PRESETS[raw]
            return ResolutionSpec(raw=raw, preset=True, width=width, height=height)
        raise ApiError(
            422,
            "INVALID_RESOLUTION",
            "resolution must be source, 480p, 720p, 1080p, 1440p, 2160p, or WxH",
        )
    if "x" in raw:
        width_text, height_text = raw.split("x", 1)
        if not width_text.isdigit() or not height_text.isdigit():
            raise ApiError(422, "INVALID_RESOLUTION", "custom resolution must look like 1920x1080")
        width, height = int(width_text), int(height_text)
        if not (MIN_DIMENSION <= width <= MAX_DIMENSION and MIN_DIMENSION <= height <= MAX_DIMENSION):
            raise ApiError(
                422,
                "INVALID_RESOLUTION",
                f"resolution edges must be between {MIN_DIMENSION} and {MAX_DIMENSION}",
            )
        if width % 2 or height % 2:
            raise ApiError(422, "INVALID_RESOLUTION", "resolution edges must be even for video encoders")
        return ResolutionSpec(raw=f"{width}x{height}", preset=False, width=width, height=height)
    raise ApiError(
        422,
        "INVALID_RESOLUTION",
        "resolution must be source, 480p, 720p, 1080p, 1440p, 2160p, or WxH",
    )


def preset_edges(resolution: str) -> tuple[int, int] | None:
    spec = parse_resolution(resolution)
    return spec.edges
