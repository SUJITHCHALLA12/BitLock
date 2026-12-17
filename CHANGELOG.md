# Changelog

All notable changes to BitLock are recorded here. Versions follow the
`app/pubspec.yaml` version (`versionName+versionCode`).

## 0.2.4+6 — 2026-12-17

First version bump since 0.2.3+5, so this build installs as a proper
in-place update (higher `versionCode`) over every signed 0.2.3 build.

### Fixed

- Sharing works on all three paths: a tappable https share link plus a
  plain share code (the credential rides in the URL fragment and never
  reaches the server), "Share file via…" attaching the encrypted
  package to any app, and an honest "Upload for recipient" flow that
  reports uploading/uploaded or the exact failure reason.
- Settings → About shows the real installed package version (read via
  `package_info_plus`) instead of a stale hardcoded string.

### Added

- AEAD round-trip and fixed-vector tests for the encryption core, and a
  refreshed `pubspec.lock`.
- `CONTRIBUTING.md` plus issue and pull-request templates.

### Known limitations

- The cloud-relayed share path still needs its two-device acceptance
  test, and the Supabase project must be unpaused before that test can
  run (issues #2 and #7).
- Biometric unlock is not in this release. The settings toggle exists
  but is not wired to key release; see
  `docs/BIOMETRIC_UNLOCK_DESIGN.md` for the proposed design and the
  decision it needs (issue #12).

## 0.2.3+5

- Local-first sharing, zero-knowledge cloud backup/share relay, and the
  share hand-off shapes recorded in `docs/DECISIONS.md` (#15–#18).
