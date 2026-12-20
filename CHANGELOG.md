# Changelog

Notable project changes are recorded here. Versions follow Semantic Versioning.

## [Unreleased]

_No unreleased changes._

## [0.4.0] - 2026-12-20

### Changed

- JobLift now runs a foreground-started job as an iOS 26 continued-processing task (`BGContinuedProcessingTask`, `UIBackgroundModes: processing`): iOS keeps the encode running in the background and shows its own Lock Screen progress with a cancel button. The silent audio loop stays as the fallback for jobs claimed while the app is already in the background and for waiting for work.

## [0.3.0] - 2026-12-20

### Fixed

- JobLift keeps encoding in the background instead of releasing the job when iOS suspends the app: a silent audio loop (`UIBackgroundModes: audio`, "Keep rendering in the background" in Settings) holds the worker awake while a job runs or it is ready for one.

## [0.2.0] - 2026-12-20

### Added

- Liquid Glass navigation styling and a day-mode appearance for the iOS app.
- Automatic GitHub releases with the unsigned IPA and source archive on every push to `main`: each release moves one minor version (v0.2.0, v0.3.0, ...) with clean names and asset filenames, replacing the `build-*` prereleases.
- Live Activity for the job this iPhone is running: Lock Screen and Dynamic Island views filled from the worker's real stage, timecode, percent, speed, ETA and thermal state, plus a Live Activity toggle in Settings.

### Fixed

- Guarded the prominent tab API for compatibility with older Xcode versions.

## [0.1.0] - 2026-12-20

### Added

- Initial RenderNode PC server, Python SDK, and native JobLift iPhone worker.
- Pairing, job leasing, resumable transfers, validation, and cross-platform server tests.
- GitHub Actions release automation for tagged versions, unsigned iOS IPA builds, and source archives.

### Fixed

- Corrected SHA-256 hashing for in-memory data.
- Made the concurrent two-worker protocol test deterministic across operating systems.
