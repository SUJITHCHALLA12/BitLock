# Format v2 + biometric unlock — implementation report (issue #12)

Date: 2026-12-18. Owner decision: implement Option B (random
vault DEK, password + biometric OR wrappers) after Claude and
ChatGPT cross-checks both recommended it. Design:
`docs/BIOMETRIC_UNLOCK_DESIGN.md`; bytes: `docs/FORMAT.md`.

## What was built

- Core: `vault_key.dart` (manifest, password wrapper, re-wrap,
  HKDF subkeys), `vault_container_v2.dart` (v2 header/containers,
  rename, container migration with per-chunk authentication).
  V1 APIs untouched; share packages stay v1.
- App: `VaultStore` format-v2 session (DEK in memory, password
  held only during migration), journalled resumable migration
  with free-space pre-check and swap reconciliation, atomic
  password change, biometric blob storage;
  `BiometricService` platform channel; Settings toggle that
  flips only on real enrolment + threat-delta dialog;
  change-password dialog; unlock-screen biometric button shown
  only when setting + blob + no pending migration.
- Android: `FlutterFragmentActivity`, `androidx.biometric`
  1.1.0, `USE_BIOMETRIC`, Keystore AES-256-GCM key
  (auth-required per use, invalidated by enrolment change,
  StrongBox preferred/TEE fallback, BIOMETRIC_STRONG,
  CryptoObject prompt), backup/data-extraction rules excluding
  the biometric blob and view temp files.
- Cloud: manifest backed up with containers; restore screens
  manifest + v1/v2 containers and refuses v2-without-manifest;
  biometric blob never uploaded.
- Version 0.3.0+7, CHANGELOG, FORMAT/BIOMETRIC docs updated.

## Verification

CI on the PR is the gate (core analyze+test, flutter
analyze+test, secrets hygiene). New tests are listed in
`docs/BIOMETRIC_UNLOCK_DESIGN.md`. Local execution was not
available to the implementing agent for this change, so no
local test summary is claimed here; the PR must not merge
until CI is green.

## Open questions / device-only

- On-device biometric matrix (enrol/unlock/invalidation/
  lockout/reboot/StrongBox-vs-TEE) — owner, closes #12.
- In-place migration of a real 0.2.4 vault on the owner's
  phone.
- `docs/SECURITY_MODEL.md` / `docs/THREAT_MODEL.md` /
  `docs/DECISIONS.md` should gain the v2 entry at merge time;
  FORMAT + BIOMETRIC docs carry the design meanwhile.
