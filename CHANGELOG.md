# Changelog

Notable project changes are recorded here. Versions follow Semantic Versioning.

## [Unreleased]

_No unreleased changes._

## [0.10.0] - 2026-12-21

### Fixed

- `web_shot` cookies reject empty or malformed cookie domains on both the PC and the iPhone, and explicit null cookie paths are rejected consistently; huge `scale` or `serve_seconds` numbers return a validation error instead of a server error.
- `serve` extend/stop are limited to jobs that are still serving, worker tokens can control only their own serve job, and repeated stop requests no longer add duplicate events.
- The iPhone access log strips the serve token and query string from rejected methods and malformed paths; huge page heights and large eval numbers no longer crash the worker, and eval results for non-JSON values are reported.
- A progress response with an unparsable `serve_deadline` no longer clears the worker's local serve deadline.

## [0.9.0] - 2026-12-21

### Added

- Scripted `web_shot` actions (`wait`, `wait_for_selector`, `click`, `type`, `scroll`, `eval`), custom request headers and cookies, and opt-in console, network-resource and `eval` diagnostics reported with job progress and stored as job events.
- `serve` job `token` (the site is served under `/<token>/` and other paths get 401), plus `POST /api/jobs/{id}/serve/extend` and `/serve/stop` controls, with `serve_deadline` and `serve_stop_requested` in progress and job JSON.
- Server schema v3 with a v2 → v3 migration for the new serve columns; Python SDK `extend_serve`, `stop_serve` and `job_events`.

## [0.8.0] - 2026-12-21

### Changed

- Fix web job reliability, diagnostics and auth hardening

## [0.7.0] - 2026-12-21

### Changed

- Simplify the JobLift app icon

## [0.6.0] - 2026-12-20

### Changed

- Add the JobLift app icon

## [0.5.0] - 2026-12-20

### Added

- Web job kinds on the PC server, iPhone worker and Python SDK: `web_shot` (WKWebView screenshot as PNG/JPEG, viewport or full page, scale 1–3), `serve` (serve an uploaded site `.zip` from the iPhone over LAN HTTP and report `served_url`, returning an access log JSON) and `view` (browse a page on the phone, tap Capture for screenshots and Done to upload a ZIP with `manifest.json` and `shots/NNN.png`).
- Server schema v2 with a migration from v1, per-kind `spec_json` validation, `output_kind` and `served_url` fields, capability routing (`supports_shot`, `supports_serve`, `supports_view`), ZIP/PNG/JPEG/JSON output validation, `.zip` input upload validation and media-typed output downloads.
- SDK methods `submit_web_shot`, `submit_serve`, `submit_view` and `wait_for_served_url`, plus `examples/web_jobs.py`.
- JobLift settings for web jobs (screenshots, local site server, live view), a live viewer screen with Capture/Done, ZIP extract/write, LocalSiteServer, website screenshot runner and new stage labels for cards, Live Activity and continued-processing tasks.

### Changed

- The Live Activity, Dashboard, Jobs list and job details adapt to web jobs: web stage rails, kind labels and no video timecode.

### Fixed

- Failed jobs keep the last worker that held the lease; job JSON carries top-level `error_code`/`error_message` beside `error`, and `GET /api/jobs/{id}/events` returns the attempt history.
- Queued jobs report why they wait (`queue_reason`, `waiting_for_capability`).
- Web screenshots capture full pages in stitched tiles (capped at 16384 px and 64 MP), use an opaque white background with readable non-HTML text, reject near-blank output as `SHOT_BLANK`, and include the URL, stage, HTTP status and WebKit/URL error hint in load failures.
- Web shots can use a backgrounded window scene; the silent audio keep-alive retries after audio interruptions and route changes, and Settings shows its state.
- Thermal `.serious` no longer blocks new jobs and runs them at a lower bitrate target; only `.critical` pauses work.
- Loopback agent trust requires a local `Host` header (DNS-rebinding guard); `/openapi.json` aliases `/api/openapi.json`; `rendernode status` shows last seen, keep-alive and queue reasons, and `served_url`.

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
