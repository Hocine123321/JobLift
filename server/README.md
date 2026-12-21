# RenderNode PC server

The PC is the master. This package runs the local HTTP API that owns pairing,
the job queue, leases, input files and verified outputs, and provides the
Python SDK that AI agents use to delegate encoding to an iPhone running JobLift.

## Install

Requires Python 3.11+ on Linux, Windows or macOS.

```bash
cd server
python -m venv .venv
# Windows: .venv\Scripts\activate   macOS/Linux: source .venv/bin/activate
pip install -r requirements.txt      # runtime
pip install -r requirements-dev.txt  # runtime + pytest
```

## Run

```bash
python -m rendernode serve
```

On first start the server creates `~/.rendernode` (override with `--data-dir`
or `RENDERNODE_DATA_DIR`) containing:

- `rendernode.sqlite3` - workers, jobs, leases, upload sessions
- `api_token` - the agent API token (also printed once on start; `python -m rendernode token` prints it again)
- `uploads/`, `outputs/`, `tmp/`

It listens on `0.0.0.0:8765` by default and advertises `_rendernode._tcp.local.`
via Bonjour so the iPhone app can find it. Nothing opens a public tunnel or
router port. Restrict it further with `--host 192.168.1.20` (a specific LAN
address) or `--no-mdns`.

Useful options and environment variables:

| CLI | Environment | Default | Meaning |
| --- | --- | --- | --- |
| `--host` | `RENDERNODE_HOST` | `0.0.0.0` | bind address |
| `--port` | `RENDERNODE_PORT` | `8765` | TCP port |
| `--name` | `RENDERNODE_SERVER_NAME` | `RenderNode on <host>` | Bonjour / display name |
| `--no-mdns` | `RENDERNODE_MDNS=0` | enabled | disable Bonjour |
| `--allow-local-input` | `RENDERNODE_ALLOW_LOCAL_INPUT=1` | disabled | allow jobs that reference a file on the PC instead of an upload |
| `--input-root DIR` | `RENDERNODE_INPUT_ROOTS` (`os.pathsep`-separated) | none | directories local inputs may come from |
| | `RENDERNODE_LEASE_SECONDS` | `60` | job lease length; expired leases requeue |
| | `RENDERNODE_OUTPUT_RETENTION_SECONDS` | `604800` | delete stored outputs after 7 days (0 keeps them) |
| `--data-dir` | `RENDERNODE_DATA_DIR` | `~/.rendernode` | state directory |
| | `RENDERNODE_API_TOKEN` | generated | agent API token (>= 16 chars) |

Other commands: `python -m rendernode pair [--ttl 600]` prints a pairing code,
`python -m rendernode status` prints workers and recent jobs,
`python -m rendernode token` prints the agent token.

## Pair an iPhone

1. Start the server on the PC. It prints its LAN URL(s), e.g. `http://192.168.1.20:8765`.
2. Run `python -m rendernode pair`. It prints a six-digit code valid for 10 minutes.
3. In JobLift open **Connection**, pick the discovered server (or enter the IP),
   type the code and tap **Pair**. The app stores the worker token in the Keychain.

Pairing codes are single use, accepted only from private/loopback addresses and
rate limited per IP. The server stores only the SHA-256 of the worker token.
A worker can be revoked by deleting its row: `sqlite3 ~/.rendernode/rendernode.sqlite3 "DELETE FROM workers WHERE id='...'"`.

## Authentication

- **Workers** send `Authorization: Bearer <worker token>` on every call. The
  leased job also needs `X-Lease-Token: <lease token>` on `ack`, `progress`,
  `fail`, `release`, `input`, `output` and `complete` calls.
- **Agents** send `Authorization: Bearer <api token>` when not calling from the
  server machine itself. A loopback call without a token is trusted as the local
  agent only when its `Host` header is `localhost`, a loopback address or one of
  this machine's LAN addresses; this blocks DNS-rebinding pages that resolve a
  foreign host name to 127.0.0.1.

## HTTP API

All JSON unless noted. Errors use `{"error": {"code": "...", "message": "...", "details": ...}}`.

Server and pairing:

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| GET | `/api/health` | none | liveness and protocol version |
| POST | `/api/pair/codes` | agent | create a pairing code (`{}` or `{"ttl_seconds": 600}`) |
| POST | `/api/pair/complete` | none (LAN only) | `{code, worker_name, model, os_version, app_version, protocol_version}` -> `{worker_id, token, server}` |
| GET | `/api/server/info` | none | name, id, protocol, chunk size |

Workers:

| Method | Path | Purpose |
| --- | --- | --- |
| POST | `/api/workers/register` | register/refresh name, capabilities, thermal state, battery, availability |
| POST | `/api/workers/heartbeat` | presence + lease renewal; returns `lease: {lease_valid, cancel_requested, lease_expires_at, state}` |
| GET | `/api/workers/status` | all workers with online/availability and an `available` count |

Worker job flow:

| Method | Path | Purpose |
| --- | --- | --- |
| POST | `/api/jobs/next` | `{"wait_seconds": 0..30}` long-polls; `200` job payload with `lease_token`, or `204` |
| POST | `/api/jobs/{id}/ack` | confirm the lease; response repeats the job and `cancel_requested` |
| POST | `/api/jobs/{id}/progress` | `{progress, stage, stage_progress, encoded_seconds?, total_seconds?, speed?, eta_seconds?, uploaded_bytes?, output_bytes?, served_url?}`; `stage` is one of `downloading`, `loading`, `capturing`, `validating`, `serving`, `viewing`, `encoding`, `verifying`, `uploading`, `completed`; `served_url` is only accepted for `serve` jobs |
| POST | `/api/jobs/{id}/release` | give the job back for another time around (no attempt consumed) |
| POST | `/api/jobs/{id}/fail` | `{code, message, retryable}`; retryable jobs requeue with backoff until `max_attempts` |
| GET | `/api/jobs/{id}/input` | raw input bytes; supports a single HTTP `Range`; `409 NO_INPUT` for URL-input jobs |
| POST | `/api/jobs/{id}/output` | `{filename, size_bytes, sha256, restart?}` -> chunk layout; returns the existing upload if it matches (resume) |
| GET | `/api/jobs/{id}/output/{upload_id}` | upload status with `missing_ranges` |
| PUT | `/api/jobs/{id}/output/{upload_id}/chunks/{index}` | raw bytes of one chunk (any order, re-send is idempotent) |
| POST | `/api/jobs/{id}/output/{upload_id}/finalize` | verify size, SHA-256 and structure for the job's `output_kind` |
| POST | `/api/jobs/{id}/complete` | `{output_upload_id}`; finalises if needed and marks the job completed (`serve` jobs need a reported `served_url`) |

Agent API:

| Method | Path | Purpose |
| --- | --- | --- |
| POST | `/api/uploads/inputs` | `{filename, size_bytes, sha256}` -> chunk layout |
| PUT | `/api/uploads/{upload_id}/chunks/{index}` | raw chunk bytes |
| POST | `/api/uploads/{upload_id}/finalize` | verify checksum; `.zip` names are validated as a site archive, every other name as MP4; required before a job |
| GET | `/api/uploads/{upload_id}` | upload status / `missing_ranges` |
| POST | `/api/jobs` | create a job (see below) |
| GET | `/api/jobs` | `?state=queued,processing&worker_id=&limit=` |
| GET | `/api/jobs/{id}` | job status |
| GET | `/api/jobs/{id}/events` | attempt and state history (`created`, `claimed`, `acknowledged`, `requeued`, `failed`, `canceled`, `completed`, `diagnostics`, `serve_extended`, …) |
| GET | `/api/jobs/{id}/wait?timeout=30` | long-poll until terminal state or timeout |
| POST | `/api/jobs/{id}/cancel` | cancel; active workers see `cancel_requested` |
| POST | `/api/jobs/{id}/retry` | new queued job with `retry_of` |
| POST | `/api/jobs/{id}/serve/extend` | `{seconds: 10..3600}`; adds time to a serving `serve` job (returns the job with `serve_deadline`) |
| POST | `/api/jobs/{id}/serve/stop` | ask a serving `serve` job to stop cleanly; the worker uploads its access log and completes (`serve_stop_requested`) |
| DELETE | `/api/jobs/{id}` | delete a finished job and its output |
| GET | `/api/jobs/{id}/output` | completed output bytes, supports `Range`; `409` if not completed, `410` if expired |

Job JSON always includes `worker_id` (also for failed jobs, naming the worker
that last held the lease), `error_code` and `error_message` top-level, and the
nested `error: {code, message}`. A queued job also carries `queue_reason`
(`waiting_for_capability`, `waiting_for_worker_online`, `workers_paused`,
`workers_busy` or `null`) and `waiting_for_capability` (for example
`supports_shot`, `h264 encode` or `supports_mux`).

The OpenAPI schema is served at `/api/openapi.json` (and `/openapi.json`); the
interactive docs are at `/api/docs`.

### Job specification

```json
{
  "input_upload_id": "…",
  "job_type": "transcode",
  "codec": "hevc",
  "resolution": "1080p",
  "fps": "source",
  "quality": "high",
  "video_bitrate_kbps": null,
  "audio": {"mode": "aac", "bitrate_kbps": 192, "channels": 2},
  "priority": 0,
  "metadata": {"prompt": "episode 3"},
  "require_hardware": false,
  "allow_upscale": false,
  "max_attempts": 2,
  "output_name": "episode-3.mp4"
}
```

- `input_upload_id` **or** `input_path` (only with `--allow-local-input`, inside the allowed roots).
- `job_type`: `transcode`, `h264`, `hevc`, `resize`, `bitrate`, `mux`, `compress`.
- `codec`: `h264`, `hevc` (encoded) or `copy` (remux only: requires `resolution: "source"`, `fps: "source"` and no quality/bitrate).
- `resolution`: `source`, `480p`, `720p`, `1080p`, `1440p`, `2160p` or even `WxH` (fits the target box, keeps aspect).
- `fps`: `source` or 1-120 (frames are duplicated/dropped to conform).
- `quality`: `low`, `medium`, `high` (bitrate targets; default `medium` when no bitrate given) or `video_bitrate_kbps` (100-300000).
- `audio.mode`: `aac` (with bitrate/channels), `copy` (stream copy when the input codec is AAC, otherwise AAC re-encode) or `none`.
- `priority`: 0-10, higher goes first, FIFO within the same priority.
- `metadata`: free-form JSON object (< 16 KiB), returned to the worker and preserved.

Quality presets are bitrate targets computed on the worker from the output
pixel count and frame rate (`low` 1.5 bps/pixel, `medium` 3, `high` 6, at 30 fps
reference, scaled by fps, clamped to sane limits). AVFoundation does not expose
constant-quality/CRF encoding for video.

### Web job kinds

`web_shot`, `serve` and `view` reuse the same queue. They ignore the video
fields, run with `codec: "none"`, `resolution: "source"`, `audio.mode: "none"`
and only route to workers whose capabilities say `supports_shot`,
`supports_serve` or `supports_view`.

- **`web_shot`** — screenshot of a web page. `url` (or `spec.url`) is required.
  `spec` accepts `width` and `height` (64–4096, default 1280×800), `scale`
  (1–3, default 1; scaled edges ≤ 8192 px, ≤ 64 megapixels), `wait_ms`
  (0–30000, default 1500), `full_page` (default false), `format` (`png` or
  `jpeg`, default `png`) and `quality` (1–100, default 85, JPEG only; quality
  with `png` is rejected). `output_kind` is `png` or `jpeg`; the default output
  name is `<host>.png` or `<host>.jpg`.
  `spec` also accepts `actions` (up to 50 steps: `wait {ms}`, `wait_for_selector
  {selector, timeout_ms?}`, `click {selector}`, `type {selector, text}`, `scroll
  {x?, y?}`, `eval {script}`), `headers` (up to 50 custom request headers,
  not Host/Content-Length/Connection/Cookie/Transfer-Encoding), `cookies` (up to
  50 `{name, value, domain?, path?, secure?}` cookies; `domain` is a hostname,
  with an optional leading `.`), and the `capture_console` /
  `capture_network` booleans. When requested, the worker reports `diagnostics`
  (final URL, title, console messages, resource timings, eval results) in job
  progress; the server stores it as a `diagnostics` event (≤ 32 KiB).
- **`serve`** — serves an uploaded site over LAN HTTP from the iPhone. Requires
  an input upload whose filename ends in `.zip` (the upload is validated as a
  ZIP archive at finalize). `spec` accepts `serve_seconds` (10–3600, default
  600), `port` (0 or 1024–65535, default 0), `index` (safe relative path,
  default `index.html`) and `token` (8–64 characters of letters, digits, `_` or
  `-`). With `token`, the reported `served_url` is
  `http://<ip>:<port>/<token>/` and requests outside that prefix get `401`.
  The worker reports the URL it is listening on with `served_url` in progress;
  completion is refused until it does. The agent can extend the serve deadline
  (`/serve/extend`) or ask it to stop (`/serve/stop`) while the job is still
  serving (`stage: serving`); worker tokens can control only their own serve
  job. The worker sees both in the progress response and stops on its own to
  upload the access log as JSON; the default output name is
  `<zip-stem>-access.json`.
- **`view`** — opens the page on the iPhone for a person to look at and capture.
  `url` is required at the top level and `spec` must be empty. The worker
  uploads a ZIP (`manifest.json` + `shots/NNN.png`, possibly zero shots);
  `output_kind` is `zip`, default name `<host>.zip`.

URL jobs store the cleaned `http(s)` URL in `spec_json.url`; `input` in the job
JSON names the host and path, and `GET /api/jobs/{id}/input` returns
`409 NO_INPUT`. `GET /api/jobs/{id}/output` serves the declared media type
(`video/mp4`, `image/png`, `image/jpeg`, `application/zip`,
`application/json`). Unknown spec keys are rejected with `422 VALIDATION_ERROR`.

The PC re-validates every output before marking a job completed: PNG
structure/IHDR/IEND, JPEG SOI/SOF/EOI, ZIP (≤ 20000 entries, ≤ 512 MiB unpacked,
no absolute, `..`, backslash or symlink entries, CRC check) and JSON (≤ 16 MiB,
must parse).

The phone captures full-page shots in viewport-sized tiles stitched into one
image (≤ 16384 px tall and ≤ 64 megapixels); `web_shot` and `view` may run
more slowly when iOS throttles the app in the background or the screen is
locked, and load failures report the failing URL, stage, HTTP status when known
and a `NSURLErrorDomain`/`WebKitErrorDomain` hint.

## Job states

```
queued -> claimed -> processing -> uploading -> completed
   ^          |                         |
   +----------+ (release, retryable fail, expired lease)
failed / canceled are terminal
```

Every active state is tied to a lease (`lease_expires_at`). A background
sweeper requeues expired leases (with backoff), cancels jobs whose cancel was
requested, fails jobs that used all attempts with `WORKER_LOST`, and removes
stale uploads and expired outputs. Updates from an old lease are rejected with
`410 LEASE_LOST` / `LEASE_EXPIRED`.

## Python SDK

```python
from rendernode import RenderNodeClient

client = RenderNodeClient("http://192.168.1.100:8765")   # token from RENDERNODE_API_TOKEN when remote
job = client.submit(
    input_file="video.mp4",          # hashed and uploaded in chunks (resumable server side)
    codec="hevc",
    resolution="1080p",
    quality="high",
)
result = client.wait(job.id)         # downloads and verifies the output
print(result.output_file)
```

Other methods: `health()`, `workers()`, `available_worker()`,
`has_available_worker()`, `wait_for_worker(timeout)`, `get_job(id)`,
`list_jobs(states=...)`, `cancel(id)`, `retry(id)`, `delete_job(id)`,
`fetch(id, dest=...)`, `upload_input(path)`.

Web jobs:

```python
shot = client.submit_web_shot(
    "https://example.com/map", width=1280, height=800, full_page=True,
    actions=[{"type": "click", "selector": "#satellite"}],
    headers={"Authorization": "Bearer token"},
    capture_console=True, capture_network=True,
)
result = client.wait(shot.id)                 # PNG written to result.output_file

site = client.submit_serve("site.zip", serve_seconds=600, port=0,
                           index="index.html", token="map-token_1234")
print(client.wait_for_served_url(site, timeout=60))   # http://<ip>:<port>/<token>/
log = client.wait(site.id).output_file       # access log JSON

view = client.submit_view("https://example.com/map")
bundle = client.wait(view.id).output_file    # ZIP with manifest.json + shots/NNN.png
```

`submit_web_shot` accepts `actions`, `headers`, `cookies`, `capture_console`
and `capture_network`; `submit_serve` accepts `token`.
`Job` exposes `job_type`, `spec`, `output_kind`, `served_url`, `serve_deadline`,
`serve_stop_requested`, `queue_reason`, `waiting_for_capability` and
`output_name`; `job_events(id)` returns the attempt history, `extend_serve(id,
seconds)` and `stop_serve(id)` control a running serve job.
`examples/web_jobs.py` is a command line wrapper around these methods.

Delegation with a local fallback:

```python
result = client.process_or_fallback(
    "video.mp4",
    fallback=lambda src, **opts: my_local_encoder(src, opts),
    worker_wait=30,                  # seconds to wait for an idle iPhone
    codec="hevc", resolution="1080p", quality="high",
)
if result.worker:
    print("encoded on iPhone", result.worker_id, "->", result.output_file)
else:
    print("encoded locally after", result.reason, "->", result.output_file)
```

`wait` raises `RenderNodeJobError` for failed/canceled jobs and
`RenderNodeTimeoutError` if the timeout passes first; a job is never reported
as successful unless the server marked it `completed` and the downloaded bytes
match the declared size and SHA-256.

## Agent integration without the SDK

Any language can use the HTTP API. Typical agent loop:

1. `GET /api/workers/status` - if `summary.available > 0`, delegate.
2. `POST /api/uploads/inputs`, `PUT` chunks, `POST .../finalize`.
3. `POST /api/jobs`, then `GET /api/jobs/{id}/wait?timeout=30` until terminal.
4. On `completed`: `GET /api/jobs/{id}/output`. Otherwise read `error` and run
   the local encoder as a fallback.

`examples/node_agent.mjs` is a dependency-free Node.js implementation.

## Tests

```bash
cd server
python -m pytest -q
```

The suite covers pairing/auth, queueing and priority, leases and fencing,
progress, cancel/retry/requeue, resumable uploads, checksum and media
validation, range downloads, retention, web job kinds and the SDK against a
real uvicorn server.

## Security notes

- LAN only by default; pairing refuses non-private client addresses.
- Worker tokens are random (48 bytes urlsafe), stored hashed; agent token is
  stored in the data dir with 0600 permissions.
- No endpoint executes shell commands or accepts arbitrary paths: inputs are
  uploads or files inside `--input-root`; upload names are sanitised; uploads and
  outputs are stored under server-generated names.
- Bearer tokens are not logged; uploads are validated before use.
- Loopback agent trust requires a local `Host` header (localhost, a loopback
  address or a LAN address of the server), which blocks DNS-rebinding requests;
  the Python server keeps the agent token in a 0600 file in its data directory
  (OS keychain storage is left to the OS-specific client).
- Traffic is plain HTTP on the LAN (no TLS); do not expose the port to the
  internet.
