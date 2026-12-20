# Changelog

Notable project changes are recorded here. Versions follow Semantic Versioning.

## [Unreleased]

_No unreleased changes._

## [0.2.0] - 2026-12-20

### Added

- Liquid Glass navigation styling and a day-mode appearance for the iOS app.
- Automatic GitHub prereleases with the unsigned IPA and source archive on pushes to `main`.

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
