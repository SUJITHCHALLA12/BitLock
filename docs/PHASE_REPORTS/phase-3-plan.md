# Phase 3 plan — local share packages (sharing that works without a backend)

Started 2026-12-05 on the owner's direct order: "database connection
still pending thus share won't work — fix this".

## Problem statement (evidence)

- `backend/supabase/` contains only empty reserved directories
  (migrations, policies, functions, seed). No Supabase project,
  credentials, or client code exist anywhere in the repo, and the
  app has no network dependency. The server-mediated sharing design
  in the Phase 2 UI docs is therefore not "pending configuration" —
  it was never built, and building it needs an external account and
  credentials (AGENTS.md §10 stop-and-ask territory).
- Production wiring hard-stubs every share path:
  `app/lib/main.dart` passes `backendConfigured: false`, an empty
  share list, and `_shareEntry` only shows "Sharing is not
  configured yet"; `BitLockRoot` hardcodes `onRevokeShare` /
  `onRedeem` stubs that always fail. `CreateShareScreen` is not
  routed from anywhere.

## Decision (recorded as DECISIONS #15)

Implement sharing locally, on the Phase 1 core's existing
password-based container format — no format change, no new crypto,
no cloud account:

- **Create**: decrypt the vault entry to an app-private temp file,
  re-encrypt it with `encryptFile` into a share package under a
  share credential, delete the temp file. The credential is the
  owner's optional passcode, or a fresh 256-bit random token whose
  only copy is the `bitlock://share/<token>` link shown once at
  creation (the recovery-key pattern, Decision #3). Only the
  SHA-256 hash of the credential is persisted (AGENTS.md secrets
  rules).
- **Deliver**: the owner picks a folder (the Export flow's pattern)
  and the package is copied there as `<name>.bitlock`; the owner
  sends that file by any channel and the passcode/link separately.
- **Receive**: the recipient picks the package file in the Received
  tab, enters the passcode (or pastes the token link), and the app
  decrypts it on-device and imports it into their vault under their
  own vault password.
- **Records**: grants persist locally (`shares.json` + package
  files under the app root's `shares/`), so the Shared tab lists
  real grants. Expiry, revocation, and access limits are enforced
  whenever redemption happens on a device holding the grant record
  (always true for the owner's own device): a revoked/expired/
  exhausted grant refuses redemption and a successful redemption
  increments the recorded count.
- **Honest limits** (stated in DECISIONS #15, not hidden): once a
  package file has been sent, BitLock cannot recall it — revocation
  deletes the copy kept on the owner's device and blocks redemption
  through the owner's record, but a recipient who already has the
  package and credential can still open it. View-only is advisory
  after a recipient imports a package into their own vault. The
  server-mediated design (Phase 3/4 cloud scope in MVP_RELEASES)
  remains future work for if/when the owner provides a backend.

## Files

New:
- `app/lib/data/local/share_store.dart` — grant persistence +
  create/redeem/revoke logic over `VaultStore` and the core.
- `app/test/share_store_test.dart` — logic-level end-to-end tests.

Extended (no rewrites):
- `app/lib/main.dart` — own a `ShareStore`, route file-details
  Share to `CreateShareScreen`, pass real shares/callbacks.
- `app/lib/app/bitlock_shell.dart` — optional pass-through
  callbacks on `BitLockRoot` (revoke, copy link, package redeem);
  preview stubs remain the defaults.
- `app/lib/features/share/received_files_screen.dart` — optional
  package-pick + package-redeem callbacks; local-model copy.
- `app/lib/features/share/create_share_screen.dart`,
  `share_management_screen.dart`, `share_models.dart` — copy and
  doc updates from "server" to the local model (honest-claims
  rule). No behaviour changes beyond copy.
- `docs/DECISIONS.md` — decision #15.
- `docs/PHASE_REPORTS/claims.md` — claim line.

## Tests

In `share_store_test.dart` (fast KDF, temp dirs, two vaults):
1. Passcode share round trip: create → grant listed active with
   `hasPasscode` → redeem into a second vault with the passcode →
   imported bytes identical to the original file.
2. Token share round trip: the link token redeems; the persisted
   records file contains neither the token nor any passcode.
3. Wrong passcode → integrity failure, nothing imported.
4. Revoked grant → redemption refused as revoked; package file
   deleted by revoke.
5. Expired grant → listed expired; redemption refused as expired.
6. Access limit 1 → first redemption succeeds and counts; second
   refused as exhausted.

Negative cases are 3–6. Existing suites must stay green unchanged
except any test asserting old share copy (checked: none do).

## Acceptance commands

```bash
(cd packages/bitlock_core && dart analyze && dart test --exclude-tags slow)
(cd app && flutter analyze && flutter test)
bash scripts/check_secrets.sh
```

## Risks / open questions

- On-device acceptance (real share-sheet hand-off between two
  phones) remains the owner's to run; this increment is verified at
  the logic and widget level only.
- Cloud sharing (Supabase) is untouched and still needs the owner
  to provide a project + credentials if it is ever wanted.
