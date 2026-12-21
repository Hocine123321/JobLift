# RenderNode / JobLift

Turn an iPhone into a hardware-accelerated video encoding worker for a PC.

The PC runs a small FastAPI server and stays the master: it pairs workers, owns
the job queue and files, leases one job at a time and verifies results. The
iPhone runs **JobLift**, a native SwiftUI app that downloads the input, validates
it, encodes with AVFoundation/VideoToolbox through `AVAssetWriter`, verifies the
output, and uploads it back.

```
AI agent / render pipeline ── SDK or HTTP ──┐
                                             ▼
                                  ┌─────────────────────┐
                                  │  FastAPI on the PC  │
                                  │  SQLite queue       │
                                  │  pairing + leases   │
                                  │  input/output store │
                                  └──────────┬──────────┘
                                             │ Bonjour + REST over LAN
                                             │ resumable byte transfers
                                  ┌──────────▼──────────┐
                                  │  JobLift on iPhone  │
                                  │  AVAssetReader      │
                                  │  VideoToolbox       │
                                  │  AVAssetWriter      │
                                  │  AVFoundation probe │
                                  └─────────────────────┘
```

## Repository layout

```
server/                     FastAPI server, Python SDK, examples and tests
  rendernode/               api, workers, jobs, storage, models
  tests/                    93 protocol/unit/SDK tests
  examples/                 delegate.py, web_jobs.py, e2e_live.py, node_agent.mjs
ios/
  RenderNode.xcodeproj      Xcode project (target RenderNode, app name JobLift)
  Sources/App               app entry point and visual system
  Sources/Dashboard         worker dashboard
  Sources/Jobs              worker engine, job runner, history, jobs screen
  Sources/Networking        API client, Bonjour discovery, resumable transfers
  Sources/Encoding          capabilities, validation, pipeline, output verifier
  Sources/Web               web screenshots, local site server, live viewer
  Sources/Settings          settings, pairing/connection screens
  Resources/Info.plist      Bonjour, local network and ATS configuration
  Resources/Assets.xcassets App icon
  Tests/                    XCTest unit tests for pure logic
```

## Quick start

### 1. Run the PC server

Python 3.11+ on Linux, Windows or macOS:

```bash
cd server
python -m venv .venv
# Windows: .venv\Scripts\activate
# macOS/Linux: source .venv/bin/activate
pip install -r requirements.txt
python -m rendernode serve
```

It prints the LAN URL, the agent API token and the data directory. State lives
in `~/.rendernode` by default. The server advertises `_rendernode._tcp.local.`
with Bonjour and never opens a public tunnel or router port.

### 2. Pair the iPhone

```bash
python -m rendernode pair
```

Enter the six-digit code in **JobLift → Connection**. The app discovers the PC
automatically, or you can type `192.168.1.20:8765`. Pairing codes are single-use,
expire after ten minutes, are accepted only from private LAN addresses and are
rate limited per IP. The worker token is stored in the iOS Keychain; the PC
stores only its hash.

### 3. Install the app on the iPhone

The project builds for the simulator and for devices without a signing identity:

```bash
xcodebuild build -project ios/RenderNode.xcodeproj -scheme RenderNode \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO
```

CI produces `JobLift-unsigned.ipa` from the same command. Install it with your
preferred sideloading route (Xcode with your team, Sideloadly/AltStore with an
Apple ID, or TestFlight if you have a paid developer account). **The app has to
run on the physical iPhone to be useful as a worker**; the simulator cannot
encode for your LAN and its encoder support differs from a device.

#### Live Activity on the Lock Screen

The IPA embeds a widget extension (`JobLiftWidget.appex`) that shows the running
job — filename, four-stage rail, timecode, percent, speed, ETA and thermal or
battery notes — on the Lock Screen and in the Dynamic Island. It is filled from
the worker's own job and progress snapshots and ends with the real outcome; it
never simulates progress. A **Live Activity** switch in Settings turns it off.

- SideStore/sideloading: choose **Keep App Extensions** when installing or
  refreshing JobLift, or the activity has no UI. On a free Apple ID each
  extension normally registers its own App ID (10 per 7 days); SideStore's
  "Use Main Profile" option shares the main profile instead.
- Updates are local to the app. While a job runs or the worker is ready to
  accept one, the worker asks iOS for a **continued-processing task** (iOS 26,
  `BGContinuedProcessingTask`): started from the foreground, it keeps the encode
  running in the background and iOS shows its own Lock Screen progress with a
  cancel button. The **silent audio loop** (`UIBackgroundModes: audio`) stays as
  the fallback for jobs that start while the app is already in the background
  and for waiting for work. The stale date marks our activity as out of date if
  iOS does stop the app, and activities left behind by a killed process are
  ended on launch.
- Push Notifications (`aps-environment`) are not available on free Apple IDs, so
  push updates from the PC are not part of this implementation.

### 4. Delegate a job

```python
from rendernode import RenderNodeClient

client = RenderNodeClient("http://192.168.1.100:8765")
job = client.submit(
    input_file="video.mp4",
    codec="hevc",
    resolution="1080p",
    quality="high",
)
result = client.wait(job.id)   # downloads and verifies the output
print(result.output_file)
```

Or from the command line:

```bash
cd server
python examples/delegate.py video.mp4 --server http://192.168.1.100:8765 \
  --codec hevc --resolution 1080p --quality high
```

`examples/node_agent.mjs` is a dependency-free Node.js version. The complete
HTTP API, job specification and SDK reference are in [server/README.md](server/README.md).

## Web jobs

Besides video, the iPhone can take web screenshots, serve a zipped site on the
LAN and let a person browse a page before capturing it:

- **Screenshot (`web_shot`)**: loads the URL in `WKWebView` on the iPhone, waits
  for the page to settle, optionally runs scripted actions (`wait`,
  `wait_for_selector`, `click`, `type`, `scroll`, `eval`), captures a PNG or
  JPEG (viewport or full page, scale 1–3) and uploads it as the job output. The
  spec can send request headers and cookies, and opt into console, loaded
  resource and `eval` diagnostics reported through job progress.
- **Local server (`serve`)**: extracts an uploaded site `.zip` into the app's
  temporary directory and serves it over LAN HTTP on the iPhone, reporting the
  URL it is listening on (e.g. `http://192.168.1.50:8080/`) through job
  progress. With `token` in the spec the site lives under
  `http://<ip>:<port>/<token>/` and requests outside it get 401. The agent can
  extend the deadline (`POST /api/jobs/{id}/serve/extend`) or stop the server
  early (`POST /api/jobs/{id}/serve/stop`); the access log is uploaded as JSON.
- **View (`view`)**: opens the URL in a viewer on the phone; a person can look
  around and tap Capture to add screenshots, then Done; the job uploads a ZIP
  with `manifest.json` and `shots/NNN.png`.

```python
shot = client.submit_web_shot(
    "https://example.com/map", width=1280, height=800, full_page=True,
    actions=[{"type": "click", "selector": "#satellite"}],
    headers={"Authorization": "Bearer token"},
    capture_console=True, capture_network=True,
)
png = client.wait(shot.id).output_file

site = client.submit_serve("site.zip", serve_seconds=600, token="map-token_1234")
print("open on the PC:", client.wait_for_served_url(site, timeout=60))

view = client.submit_view("https://example.com/map")
bundle = client.wait(view.id).output_file   # ZIP: manifest.json + shots/NNN.png
```

The PC validates PNG/JPEG structure, ZIP paths (no absolute or `..` entries,
no symlinks, 512 MiB and 20000 entries at most), JSON (16 MiB at most) and
MP4 output before marking a job completed. `serve` requires an uploaded `.zip`
input and a reported `served_url` before it can complete. Web jobs only route
to iPhones whose reported capabilities include the kind
(`supports_shot`, `supports_serve`, `supports_view`).

## What the iPhone validates before accepting work

- Job spec: codec, resolution, FPS, bitrate/quality, audio mode, hardware
  requirement and contradictions.
- Web job spec: the cleaned http(s) URL, screenshot viewport/scale/format,
  scripted actions, headers and cookies, serve duration/port/index/token, and
  ZIP entry paths (no absolute, `..`, backslash or symlink entries), before
  the iPhone loads the page or extracts the archive.
- Downloaded size and SHA-256 against the PC's declaration.
- AVFoundation readability, playability, duration and tracks.
- Runtime VideoToolbox capability list (H.264/HEVC encode, hardware encode and
  decode support) — never a hard-coded device assumption.
- HDR input: rejected for SDR encoding instead of silently tone-mapping; a
  `copy` remux preserves it.
- More than one audio track, or a multichannel source for AAC, is rejected
  rather than silently dropped or downmixed.
- `audio: copy` with a codec that cannot live in MP4 is rejected.
- The configured maximum resolution, storage headroom, thermal state, battery,
  network type and the Wi-Fi-only setting.

## Output integrity

Encoding writes to a partial file. The file is only uploaded after:

1. `AVAssetWriter` reports `completed` and no reader/writer error.
2. An `AVURLAsset` probe confirms playable duration, video codec, dimensions and
   expected audio.
3. A streaming SHA-256 and size are computed and then checked by the PC after a
   chunked upload.

The PC verifies the whole-file SHA-256 **and** MP4 structure before marking a job
completed. Progress comes from appended media timestamps and transferred bytes,
never simulated.

## Reliability model

- Jobs carry a 30–60 s lease, lease token and heartbeat. Every worker call is
  fenced by the lease; stale or expired attempts get `410` and can never
  complete a reassigned job.
- Expired leases are requeued automatically (with attempt limits); cancel is
  cooperative for active jobs and immediate for queued ones; retry creates a
  new job linked with `retry_of`.
- Output uploads are chunked and resumable; chunks are indexed and a lost
  response can be retried without restarting the whole file.
- Input downloads resume with HTTP `Range`.
- If iOS suspends the app, the worker cannot keep encoding. A short background
  task allows a checkpoint/release; if the process is suspended or killed, the
  server requeues the job when the lease expires. Background encoding is not
  promised, and a backgrounded or locked iPhone can go offline when iOS stops the
  silent audio loop; the loop retries briefly after audio interruptions and the
  CLI shows each worker's last-seen time and why a queued job is waiting.
- Thermal `.critical` and low battery release active work. `.serious` keeps
  accepting jobs with a lower bitrate target (adaptive thermal workload). The
  screen-awake setting applies only in the foreground.
- Web jobs explain what they wait for (`queue_reason`, `waiting_for_capability`),
  failed jobs keep their last worker and error fields, and `/api/jobs/{id}/events`
  exposes the attempt history and worker `diagnostics` (console messages,
  loaded resources, `eval` results, final URL and title). A running `serve` job
  reports `serve_deadline`, and the agent can extend it or ask for a clean stop
  (`serve_stop_requested`).

## Tests and CI

```bash
cd server
pip install -r requirements-dev.txt
python -m pytest -q          # 93 passed
```

The iOS tests cover geometry, address normalization, SHA-256, chunk resume and
formatting:

```bash
xcodebuild test -project ios/RenderNode.xcodeproj -scheme RenderNode \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

The GitHub Actions workflow runs server tests on Ubuntu/Windows/macOS with
Python 3.11/3.12, the iOS simulator tests, an unsigned device build and an
unsigned IPA artifact. It also checks that the shared version metadata is in sync.

## Versioning and GitHub Releases

Every push to `main` publishes one release and moves the version up by one minor
step: `v0.2.0`, `v0.3.0`, `v0.4.0`, and so on. Release names and asset
filenames carry only the version, never a build suffix.

The release workflow:

1. Computes the next version from the newest published release and `VERSION`
   with [`scripts/release.py`](scripts/release.py). It never goes below
   `VERSION` and never reuses a published version.
2. Promotes the `[Unreleased]` notes from [`CHANGELOG.md`](CHANGELOG.md) into the
   new dated section. When none were written, notes are generated from the commits
   since the previous release.
3. Commits the new `VERSION`, changelog and metadata as
   `Release vX.Y.0 [skip ci]`.
4. Runs the server tests and iOS simulator tests, builds the unsigned device app,
   and packages `JobLift-X.Y.0-unsigned.ipa` and `RenderNode-X.Y.0-source.zip`.
5. Tags `vX.Y.0`, publishes `RenderNode / JobLift vX.Y.0`, and removes the old
   `build-*` prereleases.

[`VERSION`](VERSION) stays the canonical stable SemVer version (`MAJOR.MINOR.PATCH`),
and CI checks that `VERSION`, the newest dated changelog section, the Python
package/server and every Xcode `MARKETING_VERSION` agree. To prepare a version by
hand, add notes under `[Unreleased]` and run the helper from the repository root:

```bash
python scripts/version.py --bump minor  # 0.2.0 -> 0.3.0
```

The IPA is **unsigned**; signing certificates and provisioning profiles are not
stored in this repository, so sign it with your own Apple team before installing
or distributing it.

## Honest limitations

- **Background execution depends on iOS.** A job started in the foreground runs
  as an iOS 26 continued-processing task (`UIBackgroundModes: processing`,
  `BGTaskSchedulerPermittedIdentifiers`): iOS shows its own Lock Screen progress
  and cancel, ends the task if it stops receiving progress, and can still end it
  under resource pressure or when a person cancels. A job claimed while the app
  is already in the background, and waiting for work, use a silent audio loop
  (`UIBackgroundModes: audio`) as the fallback; Low Power Mode, low battery,
  low storage, thermal pressure or memory pressure can still suspend the app, and
  the worker then releases the job back to the PC and reports the real
  interruption.
- **Physical-device hardware encoding is not exercised by CI.** The simulator
  uses the host's media stack and may not expose a hardware encoder. A true
  end-to-end run needs the iPhone on the same LAN as the server; then use
  `server/examples/e2e_live.py`.
- **`AVAssetWriter` on iOS does not provide a public per-writer “require
  hardware” switch.** Capabilities are queried from VideoToolbox and jobs that
  require hardware are only accepted when a hardware encoder is reported; the
  writer still chooses the encoder internally. “Hardware only” is therefore a
  strong preference plus validation, not a kernel guarantee.
- **No HDR tone mapping, multi-track audio, multi-source muxing, DRM or
  subtitles.** Unsupported inputs fail with a typed error instead of producing a
  quietly broken file.
- **Web shots and live view work best with the app in the foreground.**
  `WKWebView` is throttled or paused when iOS suspends the app or the screen is
  locked, so a capture can fail with `APP_BACKGROUNDED` or `PAGE_LOAD_TIMEOUT`
  (the message names the URL, stage and WebKit error). Full-page shots are
  captured in tiles and capped at 16384 px tall and 64 megapixels; blank or
  near-blank output is rejected as `SHOT_BLANK`, and JSON/plain-text documents
  render as readable text on white. Scripted actions run as injected JavaScript
  in the page (a strict site Content Security Policy can block them), and
  `eval`/console/resource diagnostics only see what the page exposes to its own
  script context. Live view relies on a person tapping Capture, and a session
  with no captures uploads a ZIP with zero shots and says so in `manifest.json`.
- **The local server is plain LAN HTTP without TLS.** It only runs while the
  iPhone app (or its background task) is alive; without a `token` anyone on the
  same network can open the reported URL, while a `token` hides the site under
  an unguessable path and returns 401 elsewhere (still in clear text). iOS may
  end the session when the app is suspended or when `serve_seconds` elapses
  (the agent can extend it with `/serve/extend` or stop it with `/serve/stop`).
  The phone never opens a public tunnel. A running serve job also occupies the
  single job slot, so other jobs wait until it ends.
- **No TLS on the LAN.** Tokens protect the API, pairing is LAN-only and a
  serve `token` only protects the site's URL path, but traffic is plain HTTP;
  do not expose the port to the internet.
- **Quality presets are bitrate targets**, not CRF, because AVFoundation does not
  expose constant-quality video encoding.
- One input and one active job per iPhone.

## Security

- Worker tokens are 256-bit random secrets, stored hashed on the PC and in the
  Keychain on the phone; agent tokens are separate. Loopback agent calls are
  trusted without a token only when their `Host` header is localhost, a loopback
  address or a LAN address of the PC, which blocks DNS rebinding.
- Pairing codes are one-time, expiring, private-network-only and rate limited.
- Uploads are size-limited, chunk-indexed, checksum-verified and structurally
  validated; filenames are sanitized and media is addressed by server-generated
  IDs, not client paths.
- Local-file input is disabled unless `--allow-local-input` and an input root are
  configured.
- No API endpoint executes shell commands.
