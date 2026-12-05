# Phase 2 addendum report: finishing layer + streaming viewer path

Date: 2026-12-05. Report for the work planned in
`phase-2-addendum-plan.md`. Closes the four gaps recorded in
`phase-2-report.md` ("Deviations and known gaps") and lifts the
64 MiB in-memory viewing ceiling for large entries. No
container-format changes; known-answer vectors untouched.

## What was built

1. **Rename (core + store).** Core `renameContainer` in
   `bitlock_streaming.dart` authenticates via `_openContainer` and
   re-seals only the metadata record under the same DEK (fresh
   nonce, same AAD, MIME type and creation time preserved); header
   and data-chunk bytes are copied verbatim through the usual
   `.part` install-on-success path. `VaultStore.renameEntry`
   validates the name (non-empty; exact 4096-byte metadata-limit
   pre-check), re-authenticates the rewritten container with
   `readContainerInfo`, and swaps via a `.bak` intermediate with
   interrupted-rename reconciliation. Rename authenticates header +
   metadata only (the `readContainerInfo` contract) and never the
   chunk chain: a chunk-tampered container renames but still fails
   closed on read, and a test pins that property so rename cannot
   launder damaged ciphertext. Recorded as DECISIONS #13.
2. **File-details routing.** Entry taps open `FileDetailsScreen`.
   View uses the viewing flow; Export goes through a folder picker
   to `VaultStore.exportFile` (the core's overwrite-refusal
   surfaces as an honest failure message); Delete calls
   `deleteEntry` and refreshes; Share reports the honest
   not-configured state (no fake shares).
3. **Settings persistence.** New `SettingsStore`: JSON in
   `<docs>/bitlock/settings.json`, temp-write + rename, defaults
   on missing/corrupt file. `BitLockRoot` gained settings
   pass-throughs; `main.dart` loads at startup and saves on
   change. `lastAccessedAt` needed no new file: `listEntries`
   seeds it from the audit log's `File viewed` events (entry IDs
   only; DECISIONS #11 intact). The settings Clear-temp-files
   action is wired through to the store.
4. **Deep links.** `MainActivity` hosts a `bitlock/deep_links`
   channel (`getInitialLink` + `onNewIntent` forwarding). Dart
   `DeepLinkService` validates the `bitlock://share/<token>`
   shape; the shell switches to the Received tab and prefills the
   redeem field. Routing never auto-redeems. No new dependencies.
5. **Streaming viewing (Phase 3 core).** `VaultStore.openForViewing`
   returns bytes at or below the view limit (unchanged
   `decryptToBytes` path) or streams via core `decryptFile` to a
   randomly named temp file in app-private `vault/view-tmp/`.
   Temp files are deleted on viewer close, swept on lock and at
   startup, and counted by the settings clear action. Viewers
   gained file variants (PDF via `PdfDocument.openFile`, image via
   `Image.file`, text reads up to the limit with a truncation
   notice). Import already streamed (`encryptFile` is
   bounded-memory) — verified in code, no change needed. Recorded
   as DECISIONS #14.

## Local verification (before push)

- Core: `dart analyze` clean; `dart test --exclude-tags slow` →
  `+43 ~1: All tests passed!` (9 new rename tests: round trip with
  byte-identical chunk region, wrong password, tampered metadata,
  trailing data, existing output, oversized name, name not in
  plaintext).
- App: `flutter analyze --no-fatal-infos` → only the 24 known
  info-level `material.dart` deprecations, nothing new;
  `flutter test` → `+32: All tests passed!` (store tests incl.
  rename / last-accessed / temp-file lifecycle, settings tests,
  deep-link shape and shell routing widget tests).
- `scripts/check_secrets.sh` passed. CLI 3 MiB round trip
  byte-identical; tampered CLI container exits 3 with no output
  file and no `.part` leftover.

## Commits pushed (2026-12-05, on top of live head `c9f415b`)

- `1b48095` docs: phase 2 addendum plan and claims
- `94abbe1` core: add renameContainer metadata re-seal
- `bb545ab` app: vault store rename, settings persistence,
  streaming view path
- `ccb14d0` app: file-details routing, deep links, streaming
  viewers
- `1747156` docs: decisions 13-14 and phase 2 report update

## CI read-back (verified after push)

- **CI run #46** on the final head `1747156`: **Success**
  (1m 7s). Jobs bitlock-core, flutter-app and secrets-hygiene all
  green; the only annotations are Node.js 20 deprecation warnings
  for actions/checkout@v4. CI runs #42–#45 on the intermediate
  commits also completed (durations 1m 8s–1m 16s).
- **Build APK run #16** on `ccb14d0` (the final code commit; the
  head commit `1747156` is docs-only): **Success** (4m 52s), only
  deprecation warnings. Run #15 on `bb545ab` also **Success**
  (4m 29s).
- **Release:** the `latest` release now carries the fresh
  `bitlock.apk` from run #16 — 49,755,185 bytes, Last-Modified
  Sat, 05 Dec 2026 04:38:26 GMT (verified by asset headers).

## Still open (the user's, unchanged from phase 2)

- The four signing secrets (KEYSTORE_BASE64, STORE_PASSWORD,
  KEY_ALIAS, KEY_PASSWORD) and the upload keystore: until then CI
  keeps producing debug-signed builds.
- On-device acceptance on the reference device, now including
  large-file viewing via the streaming path.
