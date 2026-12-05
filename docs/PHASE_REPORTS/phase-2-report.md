# Phase 2 report: local vault + secure viewer

Date: 2026-12-05. Scope per `docs/PHASE_REPORTS/phase-2-plan.md` (v0.1):
local vault, PDF/image/text viewer, FLAG_SECURE, watermark, local audit.
The UI itself was built 2026-10-27 (see `phase-2-ui-report.md`) as a
preview over sample data. This increment wires the **real vault
behaviour** behind that UI. No container-format changes; no Phase 3
scope (no cloud, no shares backend).

## What was built

### Core additions (`packages/bitlock_core`, format untouched)

- Extracted `_openContainer` from `decryptFile`: the identical
  parse → header-MAC verify → DEK unwrap → metadata-decrypt sequence,
  now shared. `decryptFile` behaviour, error mapping, and `.part`
  failure cleanup are unchanged.
- `readContainerInfo(path, password)` — authenticates the header (MAC)
  and metadata record (AEAD) and returns the decrypted metadata plus
  the authenticated plaintext length, without reading data chunks.
  Used for vault listing and unlock checks; documented as *not* a
  chunk-chain verification.
- `decryptToBytes(path, password)` — full verification identical to
  `decryptFile` (every chunk AEAD, trailing-data rejection, generic
  integrity errors, observer seam), returning plaintext in memory for
  the viewers. Nothing is written to disk.
- Tests: `test/bitlock_memory_test.dart` (7 tests) — metadata round
  trip, wrong-password rejection, tampered metadata record, tampered
  chunk, trailing data, empty/multi-chunk round trips.

### Vault store (`app/lib/data/local/vault_store.dart`)

- A vault is a directory of version 1 containers under the app
  documents folder: `vault/vault.bitlock` (a small verifier container;
  unlock = reading its authenticated metadata, so a wrong password
  fails closed with the core's generic integrity error),
  `vault/files/<random-id>.bitlock` (one container per file), and
  `vault/audit.log`.
- Metadata decision (DECISIONS #11): nothing about a file is readable
  at rest — names/sizes/timestamps come only from each container's
  encrypted metadata after unlock; on-disk names are random IDs.
- Import encrypts via the core's streaming `encryptFile`; viewing
  decrypts via `decryptToBytes` with a 64 MiB in-memory cap
  (`VaultFileTooLargeException` above it); export uses `decryptFile`
  (overwrite-refusing); delete removes the user's own container.
  Corrupted containers are skipped by listing and logged once per
  session; content reads still fail with the generic integrity error.
- Cost note: each container has its own salt, so each file operation
  costs one Argon2id derivation at production parameters (~5 s on the
  reference device). Listing a large vault is correspondingly slow;
  recorded here as a known v0.1 characteristic, not a defect.

### Audit log (`app/lib/data/local/audit_log_store.dart`)

- Append-only JSON-lines log; each line carries the SHA-256 hash of
  the previous line's hash plus its own fields (hash chain). There is
  no edit/delete API. `verifyChain()` re-reads and re-verifies.
- Details store entry IDs, never file names; the app resolves IDs to
  names in memory after unlock for display. Events recorded: vault
  created/opened, file added/viewed/exported/deleted, integrity-check
  failures.

### Wiring (`app/lib/main.dart`, `app/lib/app/bitlock_shell.dart`)

- `BitLockApp` is now stateful and owns the `VaultStore`: create and
  unlock call the real store (no more any-password preview when
  storage is available), the shell is fed real entries and audit
  events, share tabs receive an explicit empty list with
  `backendConfigured: false` (no sample shares are presented as real).
- `BitLockRoot` gained optional `onOpenEntry` / `onAddFile` /
  `onLockVault` callbacks and adopts an asynchronously-arriving
  `hasVault` while at splash/onboarding. All existing screen
  constructors and the preview defaults are unchanged.
- Open entry: decrypt in memory → route by kind to the PDF (pdfx),
  image, or text viewer (all FLAG_SECURE + watermark); other kinds
  get an honest "cannot be viewed yet" message; integrity failures
  surface only the generic message.
- Add file: system picker via `file_picker` behind the import
  screen's existing callbacks; import encrypts through the store.
- Lock drops the store's in-memory password and clears cached
  entries/events at the same moment.

### PDF rendering

- `PdfViewerScreen` now renders real pages with `pdfx`
  (`PdfControllerPinch` over `PdfDocument.openData`), replacing the
  placeholder. Decision F5 closed: pdfx is MIT-licensed (confirmed
  2026-10-17); dependencies recorded in `docs/DEPENDENCIES.md`.

### Release signing (DECISIONS #12)

- Found: CI release builds were signed with `signingConfigs.debug`.
  The debug key is regenerated on every CI runner, so **no two
  published APKs share a signature** — Android would refuse each new
  build as an update, and uninstalling wipes the app-private vault.
- Fixed in code: `app/android/app/build.gradle` now signs release
  builds from `app/android/key.properties` when present (debug key
  only as a local fallback), and `key.properties` is git-ignored.
- The matching workflow step is **prepared but not yet in the repo**:
  the GitHub API integration cannot write workflow files (403), so
  the step below must be pasted into `.github/workflows/build-apk.yml`
  through the GitHub web editor, immediately after the
  `subosito/flutter-action` step:

  ```yaml
      - name: Restore signing keystore
        if: ${{ secrets.KEYSTORE_BASE64 != '' }}
        env:
          KEYSTORE_BASE64: ${{ secrets.KEYSTORE_BASE64 }}
          STORE_PASSWORD: ${{ secrets.STORE_PASSWORD }}
          KEY_ALIAS: ${{ secrets.KEY_ALIAS }}
          KEY_PASSWORD: ${{ secrets.KEY_PASSWORD }}
        run: |
          echo "$KEYSTORE_BASE64" | base64 -d > android/app/upload-keystore.jks
          printf 'storePassword=%s\nkeyPassword=%s\nkeyAlias=%s\nstoreFile=upload-keystore.jks\n' \
            "$STORE_PASSWORD" "$KEY_PASSWORD" "$KEY_ALIAS" > android/key.properties
  ```

  Also update the release body line to say the build is signed with
  the stable release key when the secrets are configured.
- Still required from the user: create the upload keystore and add
  those four secrets. Until then CI keeps producing debug-signed
  builds. No real user vaults exist yet (every build shipped so far
  is the UI preview, which stored nothing), so no data is at risk
  today — but stable signing must land before the wired build is
  distributed for real use. The first stable-signed build cannot
  update a debug-signed install; that one transition needs an
  uninstall, which is safe only while no real vault exists.

## Verification

| Check | Result |
|---|---|
| Core `dart analyze` (Dart 3.13.5) | `No issues found!` |
| Core `dart test --exclude-tags slow` | `+34 ~1: All tests passed!` |
| Core vectors | `+5: All tests passed!` (unchanged) |
| App `flutter analyze` / `flutter test` | Via CI on the push of these commits — see the CI note below. Local Flutter was unavailable in the authoring environment. |
| App store tests | `app/test/vault_store_test.dart` (5 tests: create/unlock fail-closed, import→list→read through the real core, tamper skip/fail, audit chain + tamper detection, locked-state refusals) — run by CI with the rest of the app suite. |
| On-device acceptance (create → add → view → FLAG_SECURE → audit) | **Not run** — needs the user's physical Android device. Recorded as remaining, per the Phase 2 plan's acceptance list. |

CI note (updated by read-back after the pushes, 2026-12-05):
scheduled CI runs #30–#32 (2026-11-15/22/29) failed in the
`flutter-app` job only, on code unchanged since the green push run
#23 (2026-10-27) — that failure predates this increment (core,
large-file, and secrets jobs were green). On the Phase 2 commits
(CI runs #33–#36) `bitlock-core` and `secrets-hygiene` are green and
`flutter-app` still fails; the failing step on the 2026-11-29 run
was the test step. Separately, Build APK runs #10 and #11 (on the
Phase 2 app commit and the signing commit) failed after run #9
(2026-10-27) succeeded, so no APK of the wired build is published
yet — the `latest` release still carries the run #9 UI-preview APK.
Both failures need their job logs, which require signed-in access;
candidate causes for the Build APK failure are the newly added
plugin dependencies (pdfx, file_picker) against the current
Flutter stable / AGP versions, or the Gradle signing edit.

## Deviations and known gaps

- File-details actions (rename/export/delete) are implemented in the
  store (`exportFile`, `deleteEntry`) but the details screen is not
  routed yet; opening an entry goes straight to its viewer, per the
  vault home screen's documented contract. Rename needs a
  re-encryption flow and is not implemented.
- Settings values are session-only (not persisted); the settings
  screen's temporary-files action still honestly reports zero
  because viewers keep plaintext in memory only.
- `lastAccessedAt` is tracked in memory for the session, not
  persisted across restarts.
- Deep-link routing of `bitlock://share/...` into the Received tab
  remains unwired (Phase 3 territory; the intent filter exists).

## Open questions

1. Stable signing secrets (above) — the user's move.
2. On-device Phase 2 acceptance — the user's device.

## Addendum (2026-12-05)

The four gaps listed under "Deviations and known gaps" above —
unrouted file-details actions and rename, session-only settings,
unpersisted `lastAccessedAt`, and unwired deep-link routing — plus
the 64 MiB in-memory viewing ceiling were closed the same day in
`phase-2-addendum-report.md` (plan: `phase-2-addendum-plan.md`).
The signing workflow step described above has also since landed
(commits `7adef9a`, `e5dff11`) and the Build APK workflow is green
with Flutter pinned to 3.35.7 (`c9f415b`); the four repository
secrets and the on-device acceptance remain the user's, as recorded
in the addendum report.
