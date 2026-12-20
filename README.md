# RenderNode

RenderNode pairs a PC-side job server with an iOS worker app. The server exposes a local HTTP API and Python SDK; the iOS app contains networking, device-capability, and media-encoding components for working jobs on an iPhone or iPad.

## Components

- `server/` — Python 3.11+ API server and SDK. See [server/README.md](server/README.md) for installation, pairing, API, and usage details.
- `ios/` — Xcode project for the iOS app (`RenderNode.xcodeproj`, scheme `RenderNode`).
- `.github/workflows/ci.yml` — server test matrix, iOS simulator test/build, and unsigned device IPA artifact.

## Server quick start

```bash
cd server
python -m venv .venv
# macOS/Linux: source .venv/bin/activate
# Windows: .venv\\Scripts\\activate
python -m pip install -r requirements-dev.txt
python -m rendernode serve
```

## iOS build

Open `ios/RenderNode.xcodeproj` in Xcode and select the shared `RenderNode` scheme. CI builds without code signing and uploads the unsigned IPA as a workflow artifact; it is not an App Store-ready signed release.

The supplied archive is missing eight Swift files still referenced by the Xcode project: the app entry point, theme, worker coordinator, four UI screens, and the iOS test source. Restore those files before expecting the iOS simulator test or build jobs to pass.
