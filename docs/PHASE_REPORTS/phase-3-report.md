# Phase 3 report — local share packages

Implemented 2026-12-05 per `phase-3-plan.md` and DECISIONS #15, on
the owner's direct order to fix sharing. Working tree only — not
pushed; base is live main `e1dc2c2`.

## What was wrong (evidence)

- `backend/supabase/` held only empty reserved directories; no
  backend, project, or credentials exist, and the app has no
  network code. The "database connection" the share UI waited on
  was never built.
- Production wiring stubbed every share path: `main.dart` passed
  `backendConfigured: false` with an empty share list, file-details
  Share showed only "Sharing is not configured yet", the shell's
  revoke/redeem callbacks always failed, and `CreateShareScreen`
  was not routed from anywhere.

## What was built

- `app/lib/data/local/share_store.dart` (new): local sharing over
  the Phase 1 core's existing password-based container format —
  no format change, no new crypto, no new dependencies.
  - Create: decrypt the entry to an app-private temp file,
    re-encrypt as a share package under the share credential
    (owner passcode, or a fresh 256-bit token shown once as the
    `bitlock://share/<token>` link), delete the temp file, record
    the grant. Only the credential's SHA-256 hash is persisted.
  - Records (`shares.json` + `shares/` packages) hold no file
    metadata (DECISIONS #11): grants reference vault entry ids
    and display names resolve in memory after unlock, the audit
    log's pattern.
  - Redeem: grant-record checks first (revoked / expired /
    exhausted refused before decryption), then on-device
    decryption; wrong credentials fail through the core's AEAD
    authentication and import nothing. Success imports into the
    redeemer's vault, counts against the grant when this device
    holds the record, and records the receipt.
  - Revoke: marks the grant revoked and deletes the package copy
    kept on this device.
- Wiring: `main.dart` owns the `ShareStore`, routes file-details
  Share to `CreateShareScreen`, hands the package out through the
  Export-style folder pick, and passes real grants, received
  shares, and revoke / copy-link / package-redeem callbacks into
  the shell. `BitLockRoot`/`BitLockShell` gained optional
  pass-through callbacks; the preview stubs remain the defaults.
- Received screen: optional package picker + package redemption;
  the link-only path is unchanged for previews and tests.
- Honesty pass: share screens and models no longer claim a server
  checks anything; copy states the local model and its limits
  (revocation cannot recall sent packages; view-only is advisory
  after import). DECISIONS #15 records the design and limits.

## Verification (this machine, Flutter SDK on PATH)

Baseline before changes: core `dart analyze` clean, core tests
`+43 ~1: All tests passed!`; app `flutter analyze` 24 info-level
issues (pre-existing `material.dart` deprecation notices), app
tests `+32: All tests passed!`.

After changes:
- Core: untouched. `dart analyze` → `No issues found!`;
  `dart test --exclude-tags slow` → `+43 ~1: All tests passed!`
  (vector suites included; note `test/vectors_test.dart` named in
  AGENTS.md §7 does not exist in the repo — the vectors live in
  `test/vectors/` and run inside the suite above).
- App: `flutter analyze` → the same 24 pre-existing info-level
  issues, zero errors/warnings, none in the new files.
- App: `flutter test` → `+38: All tests passed!` — the 32
  baseline tests plus 6 new end-to-end share tests in
  `app/test/share_store_test.dart`: passcode round trip with
  byte-identical import, token round trip (with assertions that
  the persisted records contain neither the token nor the file
  name), wrong-passcode refusal importing nothing, revoked /
  expired / exhausted refusals.
- `bash scripts/check_secrets.sh` → clean.

One existing test changed: `bitlock_ui_test.dart`'s "create share
shows an error…" asserted the old error copy ("…The sharing
backend may not be configured yet."). That premise is now false —
sharing is configured locally — so the expectation was updated to
the new copy ("Share could not be created."). No other existing
test was modified.

## Cross-check (AGENTS.md §6)

1. Compiles/analyzes: yes (above). 2. Tests pass: yes, summary
lines recorded. 3. Negative cases tested: wrong passcode,
revoked, expired, exhausted (tests 3–6). 4. Callers: the shell's
share callbacks are optional with the old stubs as defaults;
existing widget tests pass unchanged apart from the one copy
expectation. 5. Spec match: container format and vectors
untouched; crypto only via core primitives; randomness from the
core's `secureRandomBytes`. 6. Boundaries: redemption checks the
record before decrypting; temp plaintext lives only in
app-private `share-tmp` and is deleted in a `finally` on both
paths; decrypt failure leaves no import (core contract). 7.
Plaintext containment: no credentials, names, or content in the
records file (hash + entry ids only), logs, or filenames (package
names are random ids). 8. Independent re-check: performed by the
implementing agent as a second read-through of the full diff
against AGENTS.md before this report was written.

## Known gaps / open questions

- On-device acceptance is still the owner's: create a share on
  one phone, send the package (e.g. WhatsApp/Drive), redeem it on
  a second phone. Logic and widget levels are proven; the
  two-device hand-off is not.
- Shipping this in a signed APK still needs the outstanding
  DECISIONS #12 setup (owner-created upload keystore + the four
  repository secrets); unchanged by this increment.
- Cloud (Supabase) sharing remains unbuilt future work; it needs
  the owner to provide a project and credentials (AGENTS.md §10).
- Share events are not written to the vault audit log (the log is
  owned by `VaultStore`); grants are visible in the Shared tab
  instead. Recorded here rather than silently skipped.
