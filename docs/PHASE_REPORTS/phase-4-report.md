# Phase 4 report — zero-knowledge Supabase cloud layer

Date: 2026-12-05. Agent: Muse (Phase 4 cloud agent). Plan:
`docs/PHASE_REPORTS/phase-4-plan.md`. Decision record: DECISIONS #16.

## What was built

An optional cloud layer over the existing local-first app. The
cloud only ever holds ciphertext: vault backup uploads the vault's
encrypted containers byte-for-byte, and the share relay stores
Phase 3 share packages byte-for-byte. No plaintext, password, key,
or plaintext file metadata ever leaves the device.

Commits on main (in order):

| Commit | Contents |
|---|---|
| `c79c42f` | Phase 4 plan + claims.md line |
| `413514b` | `docs/supabase/schema.sql`, `docs/supabase/SETUP.md`, `docs/supabase/build-apk-dart-define.patch` |
| `cd5dc98` | REST client layer: `cloud_config.dart`, `cloud_transport.dart`, `cloud_session_store.dart`, `supabase_rest_client.dart`; `http ^1.6.0`; version 0.2.0+2 |
| `921aa48` | `cloud_service.dart` (backup/restore, share relay) + `cloud_service_test.dart` (17 fake-transport tests) |
| `1f14529` | UI wiring: Settings cloud section, create-share upload action, received-tab share-code fetch, `cloudEnabled` setting + persistence, shell/main plumbing |
| `0014dc7` | DECISIONS #16, DEPENDENCIES `http` row, IMPLEMENTATION_PLAN Phase 4 status |

### Design summary

- **Schema** (`docs/supabase/schema.sql`, idempotent): private
  storage bucket `ciphertext`; table `public.ciphertext_objects`
  (owner id, opaque UUID, kind `vault`/`share`, container label for
  vault rows, SHA-256 verifier hash for share rows, size,
  timestamps, revoked flag) with kind-shape CHECK constraints and
  unique partial indexes; Row Level Security enabled with
  owner-only select/insert/update/delete policies; storage policies
  scope vault objects to the owner's folder.
- **Auth**: Supabase anonymous sign-in per install (no
  email/password). The session is persisted in app-private storage
  and refreshed on expiry. Trade-off, stated in SETUP.md: backups
  are tied to the install's anonymous account — wiping app data
  loses backup access; the vault password still gates all
  decryption.
- **Share fetch path**: recipients are not owners, so fetch goes
  through `public.fetch_share_object(p_object_id, p_verifier_hash)`
  — a narrowly-scoped security-definer RPC that returns only a
  storage path and size when the id and verifier hash match and the
  share is unrevoked and unexpired. The verifier is the SHA-256 of
  the share credential; the credential itself is never sent or
  stored server-side. The package remains the Phase 3 encrypted
  container, so the credential stays the capability (DECISIONS #15
  model, unchanged). For passcode shares the app generates a
  separate random relay token for fetching, so a low-entropy
  passcode hash is never the cloud capability.
- **Client**: plain REST over `http` (auth, storage, PostgREST, one
  RPC) instead of `supabase_flutter` — see DEPENDENCIES.md Phase 4
  note. Configuration only via `--dart-define SUPABASE_URL` /
  `SUPABASE_ANON_KEY`; with the defines absent, every cloud feature
  shows "Cloud is not configured in this build" and the rest of the
  app is untouched. All cloud actions are additionally gated on the
  user's `cloudEnabled` setting (default off), checked at call
  time.
- **Restore safety**: the backup set is staged and every file is
  screened (expected size, container magic + version) before any
  swap; the current `vault/` is moved aside intact to
  `vault-replaced-<timestamp>/` — ciphertext is never destroyed
  (AGENTS.md failure rules).

## Verification (real output)

Local, this machine (Flutter 3.50.2 local toolchain):

- Core: `dart analyze` → `No issues found!`;
  `dart test --exclude-tags slow` → `+43 ~1: All tests passed!`
  (identical to the pre-Phase-4 baseline — the core was not
  touched).
- Known-answer vectors: `dart test test/crypto_vectors_test.dart`
  → `+5: All tests passed!` (format v1 untouched; no vector
  changed).
- App: `flutter analyze --no-fatal-infos` → 0 errors, 0 warnings
  (28 info-level findings, all the pre-existing local-Flutter
  `material.dart` deprecation class; baseline was 24 of the same).
  `flutter test` → `+59: All tests passed!` (baseline 38; +17 cloud
  service tests, +4 settings/widget tests).
- Secret scan: `bash scripts/check_secrets.sh` →
  `Secrets hygiene scan passed (via rg).`

CI read-back (GitHub Actions, read from the run pages and the
Actions API):

- CI #51 (`cd5dc98`), CI #52 (`921aa48`), CI #53 (`1f14529`),
  CI #54 (`0014dc7`), CI #55 (`d9291c3`, this report's commit):
  **Success**.
- Build APK #18 (`cd5dc98`) and #20 (`1f14529`): **Success**.
- Build APK #19 (`921aa48`, the intermediate Batch D commit)
  **failed** at its `flutter build apk --release` step after
  ~40 s. The job's raw log needs authenticated access and could
  not be read from this environment, so the precise cause is
  unverified. Two facts bound it: CI #52 on the same commit was
  green (analyze + full test suite), and Build APK #20 — a strict
  superset of that tree, with the cloud layer by then fully wired
  into the app — succeeded and produced the verified APK below.
  That pattern is consistent with a transient runner/build
  failure rather than a code defect; it is recorded here rather
  than smoothed over, and if it recurs on a future push the log
  should be pulled from an authenticated session.
- The `latest` release APK built from `1f14529` was downloaded and
  verified locally with `apksigner`: versionName `0.2.0`,
  versionCode 2, 51,116,225 bytes, signer certificate DN
  `CN=sujith kumar challa, OU=cybernetic labs, …`, SHA-256 digest
  `59f5d9ae264130eb5e7a71c8767b1102de8e1cb1546843e6f5358c92825f7247`
  — the owner's stable keystore (DECISIONS #12), **not**
  debug-signed. (The release body text still says "debug-signed";
  that wording predates stable signing and is stale.)

### Negative tests (all in `app/test/cloud_service_test.dart`)

- Unconfigured build: cloud calls throw `notConfigured` and the
  fake transport records **zero** requests.
- Offline transport maps to a `network` error, not a crash.
- Wire-traffic assertions: across full backup + share upload/fetch
  flows, no recorded request URL, header, or body contains the
  vault password, an imported file's real name, its plaintext, a
  share token, or a share passcode — only ciphertext bytes and
  SHA-256 verifier hashes.
- Restore by a *different* anonymous account sees no backups and
  gets `notFound` (owner scoping works at the client contract
  level).
- Share fetch with a wrong credential, after expiry, and after
  revocation each return `notFound`; revocation also deletes the
  stored object.
- Passcode share: the relay credential differs from the passcode,
  fetching with it alone fails package authentication
  (`authFailed`), and the passcode still opens the package.
- Malformed share codes are rejected by the parser (no dot, bad
  UUID, empty credential, spaces, extra dots).
- Corrupt session file falls back to a fresh anonymous sign-in;
  an expired session is refreshed rather than replaced.
- Restore screens downloads (size + container magic/version) and
  leaves the current vault untouched on failure; a successful
  restore preserves the replaced vault's ciphertext on disk.

## Cross-check (AGENTS.md §6)

1. **Compiles/analyzes**: yes — core clean; app 0 errors/warnings.
2. **Tests pass**: summary lines above, pasted from real runs.
3. **Negative cases**: listed above; every cloud failure mode has
   a failing-path test.
4. **Callers**: `BitLockSettingsData` gained a defaulted field, so
   existing callers compile unchanged. One existing test
   (`settings_store_test.dart`) enumerated the persisted settings
   keys; it was updated to include `cloudEnabled` — a boolean
   preference, still no secrets — with the reason stated in commit
   `1f14529`'s message. Full suite green after the change.
5. **Spec match**: container format and FORMAT.md untouched;
   vectors unchanged and passing.
6. **Boundary review**: share object names are SHA-256 hashes of
   256-bit credentials; the RPC returns only a path + size on an
   exact verifier match; RLS confines rows and vault objects to
   their owner; restore validates labels against the container
   naming contract before staging. One accepted exposure, recorded
   in the schema header, SETUP.md, and DECISIONS #16: Supabase
   storage cannot distinguish listing from download under `share/`,
   so any signed-in user could enumerate share object *names*
   (hashes) and download ciphertext — the credential remains the
   capability.
7. **Plaintext containment**: uploads stream the on-disk
   ciphertext files; the service layer never opens a container.
   The fake-transport wire assertions above are the proof test.
8. **Independent re-check**: not performed by a second agent in
   this run — flagged here for the owner's review of this report
   and the diff before the cloud is switched on.

## Deviations

- Schema and setup docs live in `docs/supabase/` (per the task
  brief) rather than the `backend/supabase/` reservation named in
  AGENTS.md §1; the reserved directories remain untouched.
- AGENTS.md §7 names `test/vectors_test.dart`; that file does not
  exist — the known-answer vectors are `test/crypto_vectors_test.dart`
  (data in `test/vectors/`). The §7 command was run against the
  real file.
- The workflow change that passes the Supabase secrets as
  dart-defines cannot be pushed through the API (workflow edits
  are restricted), so it ships as
  `docs/supabase/build-apk-dart-define.patch` for web-editor
  application — see SETUP.md step 6.

## Known gaps / blocked

- **Live end-to-end verification is BLOCKED** on the owner's
  Supabase project: no project, URL, or anon key exists yet, so no
  claim is made that the schema has run anywhere or that a real
  round trip works. Exact unblock steps: SETUP.md steps 1–6
  (create project → enable anonymous sign-in → run schema.sql →
  check the storage size limit → add `SUPABASE_URL` +
  `SUPABASE_ANON_KEY` repository secrets → apply the workflow
  patch), then the on-device checks in SETUP.md step 7.
- The persisted anonymous session file (`cloud-session.json`) is
  stored unencrypted in app-private storage, like the settings
  file. It grants access to ciphertext only; the vault password
  still gates decryption. Encrypting it (e.g. via the platform
  keystore) is a possible future hardening, not done here.
- Supabase's default per-file storage limit (50 MiB) can reject
  very large vault containers; SETUP.md step 4 covers raising it.
- On-device acceptance of the cloud flows has not run (no device
  in this environment).

## Open questions

- None blocking. When the owner's project exists, the first live
  run should re-check two behaviours the fake transport could only
  model: the storage duplicate-object error shape (mapped to the
  conflict kind in `SupabaseRestClient.uploadObject`) and the RPC's
  empty-result behaviour for expired shares.
