# Phase 2 addendum plan: finishing layer + streaming viewer path

Date: 2026-12-05. Closes the four gaps recorded in
`phase-2-report.md` ("Deviations and known gaps") and lifts the
64 MiB in-memory viewing ceiling for large entries. This is a
Phase 2 addendum, not repo-Phase 3 (cloud/sharing stays untouched).
No container-format changes; known-answer vectors untouched.

## Baseline (run before any edit, 2026-12-05, local Flutter 3.50.2)

- Core: `dart analyze` → No issues found; `dart test
  --exclude-tags slow` → `+34 ~1: All tests passed!`
- App: `flutter analyze --no-fatal-infos` → only the 24 known
  info-level `material.dart` deprecation notices (the reason CI uses
  `--no-fatal-infos`); `flutter test` → `+20: All tests passed!`
- Live main head: `c9f415b` (CI run #40 green, Build APK run #14
  green, wired APK published).

## Scope and design

### 1. Rename (core + store)

The file name lives only in the container's encrypted metadata
record, AEAD-sealed under the file's DEK with AAD bound to the file
ID and header MAC. Rename therefore needs no data re-encryption:

- Core gains `renameContainer(inputPath, outputPath, password,
  {newFilename})` in `bitlock_streaming.dart`: authenticates via the
  existing `_openContainer`, re-seals a metadata record carrying the
  new name (same MIME type and creation time, fresh nonce, same
  DEK/AAD), writes header bytes verbatim + new metadata record +
  the data-chunk bytes copied verbatim (exactly
  `plaintextLength + chunkCount * (nonce + tag)` bytes, then a
  trailing-data check), all through the usual `<output>.part`
  install-on-success path. Failure semantics identical to
  `decryptFile`: generic `BitlockIntegrityException`, `.part`
  deleted, nothing at the output path, DEK cleared.
- `VaultStore.renameEntry` validates the name (non-empty after trim;
  renamed metadata must fit the core's 4096-byte metadata limit,
  checked exactly against the current metadata), calls the core
  into a non-`.bitlock` temp name, re-authenticates the result with
  `readContainerInfo`, then swaps it into place via a `.bak`
  intermediate so an interrupted rename never leaves the entry
  listed twice or half-written; stale temp/backup files from an
  interrupted rename are reconciled on the next rename. Appends a
  `File renamed` audit event (entry ID only, per DECISIONS #11).

### 2. File-details routing (app wiring)

Tapping an entry now opens `FileDetailsScreen` (previously tapping
went straight to a viewer):

- View → the existing open-for-viewing flow.
- Export → `FilePicker.platform.saveFile` destination, then
  `VaultStore.exportFile` (core overwrite-refusal surfaces as an
  honest failure message).
- Delete → `VaultStore.deleteEntry`, pop, refresh.
- Rename → `VaultStore.renameEntry`, pop, refresh.
- Share → honest "sharing is not configured yet" message
  (backend remains unconfigured; no fake shares).
- The settings tab's Clear temporary files action is wired through
  the shell to `VaultStore.clearViewTempFiles` (it becomes real
  with item 4); it previously always reported zero.

### 3. Persistence (settings + last-accessed)

- New `SettingsStore` (`app/lib/data/local/settings_store.dart`):
  `BitLockSettingsData` as JSON in `<docs>/bitlock/settings.json`,
  written via temp-file + rename. The settings class holds no
  secrets by design; corrupt or missing files fall back to
  defaults. `BitLockRoot` learns `initialSettings` /
  `onSettingsChanged` pass-throughs to the shell (the shell already
  accepts both); `main.dart` loads at startup and saves on change.
- `lastAccessedAt` persistence needs no new file: the audit log
  already records every `File viewed` event with a timestamp.
  `listEntries` now seeds its in-memory map from the log (newest
  `File viewed` per entry ID), so access times survive restarts.
  No new on-disk metadata is created (DECISIONS #11 holds: the log
  stores entry IDs only).

### 4. Streaming viewing path for large entries (app)

- `VaultStore.openForViewing(entry)` returns a sealed result:
  bytes for plaintext ≤ the view limit (today's `decryptToBytes`
  path, unchanged), or a temp file for larger entries, produced by
  the core's streaming `decryptFile` into
  `vault/view-tmp/<random>.tmp` (app-private, random name — no file
  name or content in the name). `decryptFile`'s own contract gives
  the hygiene: plaintext reaches the final temp path only after
  every chunk and EOF verify; failures leave nothing behind.
- Lifecycle (the Phase 4 hygiene rules, applied now): the temp file
  is deleted when the viewer route closes, swept when the vault
  locks, swept at app start (a crashed session's leftovers), and
  counted/deleted by the settings Clear temporary files action.
- Viewers gain file variants without changing existing
  constructors: PDF via `PdfDocument.openFile`, image via
  `Image.file`, text by reading the temp file up to the view limit
  and marking the preview truncated (a `notice` slot on
  `TextViewerScreen`). Kind `other` still gets the honest
  cannot-view message and its temp file is deleted immediately.
- `VaultStore` gains a test-only override for the view limit (the
  same pattern as the existing KDF override) so tests need not
  encrypt 64 MiB.
- Import already streams (`encryptFile` is bounded-memory), so no
  import change is needed; this is recorded, not assumed — see the
  report.

### 5. Deep-link routing to Received (app + Android)

- `MainActivity` gains a `bitlock/deep_links` method channel:
  `getInitialLink` returns the launch intent's data string;
  `onNewIntent` forwards warm links to Dart. No new dependencies.
- Dart `DeepLinkService` (`app/lib/app/deep_link_service.dart`)
  validates the `bitlock://share/<token>` shape (single non-empty
  token segment) before anything is routed.
- `BitLockApp` holds a pending link (cold or warm) and passes it
  through `BitLockRoot` to the shell; the shell switches to the
  Received tab and the Received screen prefills its link field.
  Routing never redeems by itself — opening a link grants nothing;
  the user still taps Redeem (and the backend is unconfigured, so
  redemption honestly reports unavailable).

## Files

Create:
- `app/lib/data/local/settings_store.dart`
- `app/lib/app/deep_link_service.dart`
- `packages/bitlock_core/test/bitlock_rename_test.dart`
- `app/test/settings_store_test.dart`
- `docs/PHASE_REPORTS/phase-2-addendum-plan.md` (this file)
- `docs/PHASE_REPORTS/phase-2-addendum-report.md` (after verification)
- `docs/PHASE_REPORTS/claims.md` (coordination claim)

Modify (extend, never replace):
- `packages/bitlock_core/lib/src/streaming/bitlock_streaming.dart`
  (add `renameContainer`)
- `app/lib/data/local/vault_store.dart` (rename, last-accessed
  seeding, `openForViewing`, view-temp lifecycle)
- `app/lib/main.dart` (details routing, export/delete/rename/share
  actions, settings load/save, deep-link intake, temp sweep)
- `app/lib/app/bitlock_shell.dart` (pass-throughs: settings,
  clear-temp, share link; Received tab routing)
- `app/lib/features/share/received_files_screen.dart`
  (`initialLink` prefill)
- `app/lib/features/viewer/pdf_viewer_screen.dart` /
  `image_viewer_screen.dart` (file variants)
- `app/lib/features/viewer/text_viewer_screen.dart` (`notice`)
- `app/android/app/src/main/kotlin/com/sujithchalla/bitlock/MainActivity.kt`
  (deep-link channel)
- `app/test/vault_store_test.dart`, `app/test/bitlock_ui_test.dart`
  (new tests)
- `docs/DECISIONS.md` (rename + temp-view decisions),
  `docs/PHASE_REPORTS/phase-2-report.md` (pointer to this addendum)

No workflow files are touched (the connector cannot write them and
none are needed). No new dependencies, so `docs/DEPENDENCIES.md`
needs no entry.

## Tests

Core (`bitlock_rename_test.dart`, fast KDF):
- rename round trip: metadata shows the new name with MIME/created
  preserved; plaintext decrypts byte-identical; the data-chunk byte
  region is byte-identical to the original container's.
- wrong password → `BitlockIntegrityException`; no output, no
  `.part` left behind.
- tampered metadata record → integrity exception; no output.
  (Rename authenticates header + metadata — the `readContainerInfo`
  contract — and never decrypts the chunk chain; a tampered chunk
  is copied verbatim and still fails closed on read. That property
  is tested explicitly so rename cannot launder a damaged
  container into a readable one.)
- trailing data after the chunk region → integrity exception.
- output already exists → `FileSystemException`.
- oversized resulting metadata → `ArgumentError`; no output.

App:
- `renameEntry`: list shows the new name, content still reads,
  audit gains `File renamed`; empty name → `ArgumentError`; locked
  → `StateError`; tampered renamed container fails on read.
- last-accessed: view in one store instance, re-open the vault in a
  fresh instance, `listEntries` still reports the access time.
- `openForViewing`: small entry → bytes variant with exact bytes;
  entry above a lowered test limit → file variant whose bytes equal
  the source; temp file deleted by `deleteViewFile` and counted by
  `clearViewTempFiles`; tampered large entry → integrity exception
  and no temp file left in `view-tmp`.
- `SettingsStore`: save/load round trip; missing file → defaults;
  corrupt file → defaults.
- Widget: shell given a share link selects the Received tab and
  prefills the link field; details screen rename/export/delete
  callbacks fire (existing screen-level tests keep passing).

## Acceptance commands

```bash
(cd packages/bitlock_core && dart analyze && dart test --exclude-tags slow)
(cd packages/bitlock_core && dart test test/vectors_test.dart)  # if present; else the vectors suite in the full run
(cd app && flutter analyze --no-fatal-infos && flutter test)
bash scripts/check_secrets.sh
```

Then push in small commits and read back the CI run and the Build
APK run; only green runs count as success.

## Risks and open questions

- pdfx `PdfDocument.openFile` renders from a file path; the temp
  file must outlive the viewer route — deletion happens after the
  route pops, in the same flow that created it.
- The shell's settings state is created once per shell mount; the
  production wiring loads settings before unlock, so the shell
  receives persisted values as its initial values.
- A rename interrupted between the backup swap steps can leave a
  `.bak` container that the vault list does not show; the next
  rename of that entry reconciles it. Recorded in the report.
- On-device acceptance (large-file viewing on the reference
  device) remains the user's, as with Phase 2.
