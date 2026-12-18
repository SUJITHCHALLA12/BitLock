# Changelog

All notable changes to BitLock are recorded here. Versions follow the
`app/pubspec.yaml` version (`versionName+versionCode`).

## 0.3.0+7 — 2026-12-18

### Added

- **Format v2 vault key + biometric unlock (issue #12).** A random
  vault DEK is wrapped independently by the vault password
  (Argon2id, manifest in `vault/vault.json`) and, when enrolled,
  by an Android Keystore key that requires a fresh strong
  biometric for every use (CryptoObject-bound, invalidated when
  biometric enrolment changes). Either unlocks the vault — this
  is alternative unlock, not two-factor. The password itself is
  never stored. Enrol/disable in Settings → Biometric unlock;
  the toggle flips only after enrolment really happened.
- **Change vault password** in Settings. It re-wraps the vault
  key only — no file is re-encrypted — and is crash-safe:
  exactly one of the old/new passwords works after an
  interruption at any point.
- Existing v1 vaults migrate automatically on first password
  unlock (journalled, resumable, free-space checked; a vault
  that cannot migrate yet still unlocks and retries next time).

### Changed

- Cloud backup now includes the format-v2 manifest (required to
  open a restored v2 vault) and refuses to restore v2 containers
  without one. The biometric blob is never backed up or
  uploaded; re-enrol after a restore.
- Container operations no longer run Argon2id per file once the
  vault is unlocked (per-file keys unwrap under the vault key),
  so listing/opening files is faster after unlock.

### Known limitations

- Biometric unlock needs on-device verification before issue
  #12 closes (enrol, unlock, enrolment-change invalidation,
  lockout, reboot) — CI covers the Dart/core half only.
- The cloud-relayed share path still needs its two-device
  acceptance test, and the Supabase project must be unpaused
  before that test can run (issues #2 and #7).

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
