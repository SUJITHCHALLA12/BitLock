# Phase 4 plan — zero-knowledge Supabase cloud layer (backup, restore, share relay)

Started 2026-12-05 on the owner's direct order: "create a supabase
database for bitlock and connect it with the app and get ready the
build". Live main at start: `198d7df` (Phase 3 local sharing +
stable signing setup). Baseline before changes: core
`dart analyze` clean, `dart test --exclude-tags slow` → `+43 ~1`;
app `flutter analyze --no-fatal-infos` → 24 known info-level
findings (local newer-Flutter `material.dart` deprecations only),
`flutter test` → `+38: All tests passed!`.

## Design rule (from the task; restates DECISIONS #1 and the
## SECURITY_MODEL ciphertext-only default)

The cloud only ever holds ciphertext. Supabase stores encrypted
container bytes and encrypted share packages exactly as the existing
format produces them. No plaintext, no passwords, no keys, and no
plaintext file metadata ever leave the device. Server-side metadata
is limited to opaque IDs, byte sizes, and timestamps — plus, for
vault backups, the on-disk container file name, which is itself an
opaque random ID (or the literal `vault.bitlock` verifier name) per
DECISIONS #11. Anything that would send more than that is out of
design, not a trade-off to negotiate.

## Decision summary (to be recorded as DECISIONS #16)

- **Transport: plain REST over `package:http`**, not
  `supabase_flutter`. One small BSD-licensed dependency instead of a
  large SDK tree; full control over streamed upload/download of
  large containers; every call is visible in one client file, which
  the zero-knowledge claim needs (auditable egress); and the client
  logic is unit-testable against a fake transport with no platform
  channels. Recorded in `docs/DEPENDENCIES.md`.
- **Auth: Supabase anonymous sign-in per install.** No email or
  password — fits the local-first model (DECISIONS #15). Trade-off,
  stated honestly in SETUP.md and the decision: backups are tied to
  the anonymous account held by that install; losing the install's
  session (app data wiped) loses access to its backup rows even
  though the ciphertext may still exist server-side. The vault
  password still gates all decryption, so a leaked session exposes
  ciphertext only.
- **Config only via `--dart-define`**: `SUPABASE_URL` and
  `SUPABASE_ANON_KEY` are read with `String.fromEnvironment`.
  Nothing is committed. When either is absent, every cloud feature
  shows "cloud is not configured in this build" and the rest of the
  app is untouched. An in-app opt-in (`cloudEnabled` setting,
  default off) gates all network use even in configured builds.
- **Share fetch by capability**: a share row stores
  `verifier_hash = SHA-256(relay credential)`, never the credential.
  The recipient's fetch goes through a `security definer` RPC that
  returns the storage path only when object id + verifier match and
  the share is neither revoked nor expired. The relay credential is
  the share token itself for token shares; for passcode shares the
  app generates a separate random relay token at upload, so a
  low-entropy passcode hash is never used as a cloud capability.
  The package is still the Phase 3 encrypted container: fetching it
  yields ciphertext, and opening it still needs the share
  credential. See `docs/supabase/schema.sql` for the storage-policy
  design and its documented listing caveat.

## Files

Create:
- `docs/supabase/schema.sql` — private `ciphertext` bucket,
  `public.ciphertext_objects` index table, RLS (owner-only rows),
  storage policies (owner folder; share-prefix insert/read by
  unguessable capability name; owner delete of own share objects),
  `fetch_share_object` security-definer RPC, `updated_at` trigger.
- `docs/supabase/SETUP.md` — owner steps: create project, run the
  schema, enable anonymous sign-in, add the two GitHub secrets,
  apply the workflow patch, limits and trade-offs.
- `docs/supabase/build-apk-dart-define.patch` — the exact
  `.github/workflows/build-apk.yml` change (the connector cannot
  edit workflows; applied later via the web editor). The build must
  also pass with no defines — that is the CI state until the
  secrets land, and the patch keeps it that way.
- `docs/PHASE_REPORTS/phase-4-plan.md` (this file) and, at the end,
  `docs/PHASE_REPORTS/phase-4-report.md`.
- `app/lib/data/remote/cloud_config.dart` — dart-define config.
- `app/lib/data/remote/cloud_transport.dart` — HTTP transport
  abstraction + `package:http` implementation + response helpers.
- `app/lib/data/remote/cloud_session_store.dart` — anonymous
  session persistence (app-private JSON; refresh token only, no
  vault material).
- `app/lib/data/remote/supabase_rest_client.dart` — auth, storage,
  REST index, and RPC calls over the transport; sanitised errors.
- `app/lib/data/remote/cloud_service.dart` — backup/restore and
  share-relay operations the UI calls; share-code format/parse;
  upload records for cloud revocation.
- `app/test/cloud_service_test.dart` — fake-transport unit tests
  (below) plus settings/widget coverage for the cloud section.

Extend (smallest change, contracts preserved):
- `app/pubspec.yaml` — add `http`, bump version to `0.2.0+2`
  (MVP_RELEASES: v0.2 = Phase 3 + Phase 4 cloud).
- `app/lib/features/settings/settings_screen.dart` —
  `BitLockSettingsData.cloudEnabled` (default false) and a Cloud
  section: honest not-configured state, enable switch, Back up
  now, backup list, Restore with confirmation.
- `app/lib/data/local/settings_store.dart` — persist
  `cloudEnabled` (additive key; missing key loads the default).
- `app/lib/app/bitlock_shell.dart` — forward the cloud callbacks
  Root → Shell → Settings tab.
- `app/lib/features/share/create_share_screen.dart` — optional
  "Upload for recipient" action on the created-share card; shows
  the cloud share code on success.
- `app/lib/features/share/received_files_screen.dart` — optional
  "Fetch with share code" field next to the local package import;
  a successful fetch fills in the package (and the link, when the
  code carries the share token) and the existing Redeem flow
  finishes the job.
- `app/lib/main.dart` — build the cloud service from the
  environment, wire backup/restore/upload/fetch/revoke callbacks,
  gate them on configured + enabled, lock the vault after a
  restore, and include cloud downloads in the settings
  clear-temporary-files count.
- `docs/DECISIONS.md` (#16), `docs/DEPENDENCIES.md` (`http`),
  `docs/IMPLEMENTATION_PLAN.md` (Phase 3 pushed; Phase 4 state),
  `docs/PHASE_REPORTS/claims.md` (claim line).

Not touched: `packages/bitlock_core` (no format or crypto change),
`.github/workflows/*` (patch prepared instead), the container
format, any known-answer vector.

## Behaviour contracts

- **Backup** copies `vault/vault.bitlock` and `vault/files/*.bitlock`
  byte-for-byte, streamed, to `<uid>/<label>` in the bucket and
  upserts one index row per container (kind `vault`). The audit log,
  settings, and share records are local-only and are never uploaded
  (the audit log is not a container). Backup needs no unlock: it
  copies ciphertext from disk.
- **Restore** downloads the owner's `vault` rows to a staging
  directory, screens every file against the container magic/version
  (`BitlockFormat`), then swaps: the current `vault/` directory is
  moved aside intact to `vault-replaced-<timestamp>/` (ciphertext
  is never destroyed, per AGENTS.md failure rules) and the staged
  set becomes `vault/`. The app then locks, and the existing unlock
  flow takes over — the backup's vault password is what opens it.
- **Share upload** streams the existing package file to
  `share/<verifier_hash>.bitlock` and inserts the index row. The
  share code shown to the owner is `<object-id>.<relay-credential>`.
- **Share fetch** parses the code, calls the RPC, downloads the
  package into app-private `cloud-downloads/`, and hands it to the
  unchanged local redeem flow.
- **Cloud revoke**: revoking a grant also marks its cloud row
  revoked and deletes the cloud object, best-effort, via the upload
  record kept on this device (object IDs only). A package a
  recipient already downloaded is governed by DECISIONS #15's
  stated limits, unchanged.

## Tests (including negative tests)

Against an in-memory fake transport that records every request:
- Unconfigured build: service reports not configured; backup,
  upload, and fetch fail with the not-configured error and send
  nothing.
- Anonymous sign-in happens once and the session is reused across
  service instances; an expired session is refreshed; a corrupt
  session file falls back to a fresh sign-in.
- Backup of a real (fast-KDF) vault uploads the verifier and file
  containers byte-identically, streams them, and writes index rows
  whose fields are only the allowed set; the vault password, the
  imported file's name, and its plaintext appear in no request URL
  or body.
- Restore into a fresh root reproduces a vault that unlocks with
  the original password and lists the same entries; restore over an
  existing vault preserves the replaced containers on disk.
- Share upload sends the package bytes only; the share token
  appears in no request (only its SHA-256 does, in the object name,
  the row, and the RPC body).
- Share fetch: wrong credential, expired share, and revoked share
  all fail as not-found; the right code downloads byte-identical
  ciphertext that the existing redeem flow opens.
- Share-code format/parse round trip and rejection of malformed
  codes.
- Settings: `cloudEnabled` persists through the settings store;
  the settings screen shows the not-configured state when the
  build has no cloud config.

## Acceptance commands

```bash
(cd packages/bitlock_core && dart analyze && dart test --exclude-tags slow)   # unchanged baseline
(cd app && flutter pub get && flutter analyze --no-fatal-infos && flutter test)
bash scripts/check_secrets.sh
```
plus CI read-back after push: the `CI` workflow (core, flutter-app,
secrets-hygiene jobs) and the `Build APK` workflow both green on
the final head, and the published APK's signer certificate checked
against the owner's keystore fingerprint (SHA-256 begins
59:F5:D9:AE).

## Risks and open questions

- No Supabase project exists yet and none can be created from here
  (external account — AGENTS.md §10). Everything server-side is
  therefore verified by construction and by the fake-transport
  tests, **not** against a live project; SETUP.md carries the exact
  owner steps and the report marks live verification BLOCKED on
  them, not passed.
- Supabase storage per-file size limits are a project setting; very
  large containers may need the limit raised (noted in SETUP.md).
- Storage RLS cannot distinguish "list" from "get" on the share
  prefix: share object names are unguessable (SHA-256 of a 256-bit
  credential), but a signed-in user who lists the share folder
  could harvest object names and download ciphertext. The packages
  remain encrypted under the share credential; the residual risk
  and why it is accepted are documented in schema.sql and
  DECISIONS #16 rather than hidden.
