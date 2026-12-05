# Phase 4 share-fix — plan (owner-reported share UX defects, 2026-12-05)

Owner's on-device report, two problems:

1. Creating a share produces a `bitlock://share/<token>` link. Sent to
   someone (e.g. via WhatsApp) it shows as plain text and does not
   open — custom schemes are not auto-linkified by messaging apps,
   and there is no https path at all today.
2. "Upload for recipient" (Phase 4 cloud relay) is opaque: the
   button is offered whenever the *build* is cloud-configured, but
   the upload silently returns null when cloud is off in Settings,
   and every failure collapses into one generic sentence. The owner
   cannot tell how it works or whether it worked.

Plus a follow-up owner requirement in the same release: direct file
sharing — send the encrypted package itself as an attachment through
the Android share sheet (WhatsApp/Telegram), and let a received
`.bitlock` attachment open in BitLock.

## Diagnosis (evidence in the report)

- Share output today is the raw `bitlock://share/<value>` string
  (`ShareStore.createShare`, `share_store.dart`), shown as text with
  a Copy button (`create_share_screen.dart`). No https URL exists
  anywhere in the app; `DeepLinkService.isShareLink` accepts only
  the `bitlock` scheme; the manifest declares only that scheme.
- The link is only the *key*: the recipient also needs the package
  (file hand-off or cloud upload). Nothing in the shared text says
  so, so a link sent alone reads as broken.
- Upload trace (client vs `docs/supabase/schema.sql`): storage path
  `share/<sha256-hex>.bitlock`, index-row fields, and the
  `fetch_share_object(p_object_id, p_verifier_hash)` RPC names all
  match. The defect is in the app layer: `_uploadShareForRecipient`
  (main.dart) swallows every failure into `null`, and the screen
  cannot distinguish "cloud off in Settings" from a network error.
- No incoming-file handling exists: MainActivity hosts only the
  deep-links channel; the manifest has no VIEW/SEND filter for
  files; no share-sheet (share_plus) usage exists.

## Changes

New files:

- `app/lib/app/share_link.dart` — `ShareLinks`: the one place that
  builds and parses share references. Landing base
  `https://sujithchalla12.github.io/BitLock/share/`; `webLink`,
  `appLink`, `valueFrom` (accepts `bitlock://share/<v>`, the https
  landing URL with the value in the fragment or as last path
  segment, or a bare typed code), `isShareLink` (full links only,
  host-checked — `https://example.com/share/abc` stays invalid, as
  the existing test pins), and `shareMessage` (https link + plain
  code + instruction lines, including the file-attachment path).
  The credential travels in the URL *fragment* (`#…`), which
  browsers never send to the hosting server.
- `app/lib/app/incoming_file_service.dart` — `IncomingFileService`
  over a new `bitlock/incoming_files` method channel (initial file
  + warm `onFile` events), plus the pure screening helper
  `looksLikeContainerHeader(bytes)` (magic + version, the same
  screen the cloud restore path uses).
- `docs/share/index.html` — the static landing page GitHub Pages
  serves from the `docs/` folder: reads the fragment locally (no
  network call carries the credential), shows the code with a copy
  button, an "Open in BitLock" button (`bitlock://share/<code>`),
  and a no-BitLock note linking to the releases page.
- `app/test/share_link_test.dart` — parsing/building/screening
  tests (positive and negative).

Extended files:

- `app/lib/app/deep_link_service.dart` — validation delegates to
  `ShareLinks.isShareLink` (bitlock + landing https).
- `app/lib/features/share/share_models.dart` — `ShareUploadResult`
  (code or a specific failure reason) so the UI stops guessing.
- `app/lib/features/share/create_share_screen.dart` — result card
  shows the full share message with "Copy share message"; a
  "Send the package file" section with "Share file via…" (share
  sheet) when wired; the cloud section gets honest states:
  uploading (progress + "the code appears when the upload
  finishes"), uploaded (code + fetch instruction + copy), failed
  (the specific reason + retry). `onUploadForRecipient` now
  returns `ShareUploadResult`.
- `app/lib/features/share/received_files_screen.dart` — link
  validation delegates to `ShareLinks` (bitlock link, landing URL,
  or bare code all accepted); new `initialPackagePath` prefill for
  files routed in from other apps, mirroring `initialLink`.
- `app/lib/app/bitlock_shell.dart` + `app/lib/main.dart` —
  `sharePackagePath` routing to the Received tab, mirroring
  `shareLink`; upload callback returns reasons (not configured /
  cloud off in Settings / CloudException message / network);
  `_sendSharePackageFile` copies the *encrypted* package to the
  cache dir and fires the share sheet via share_plus with the
  share message as the accompanying text; incoming files are
  screened (size + container header) before routing, with a
  plain-language refusal when the file is not a BitLock package;
  `_redeemPackage` extracts the credential via `ShareLinks`.
- `app/android/.../AndroidManifest.xml` — intent filters: https
  landing URL (host `sujithchalla12.github.io`, pathPrefix
  `/BitLock/share`), ACTION_VIEW for content/file
  `application/octet-stream`, ACTION_SEND for
  `application/octet-stream`. The octet-stream filters mean BitLock
  is offered for generic binary files; the in-app header screen is
  what refuses non-BitLock files, and DECISIONS records this.
- `app/android/.../MainActivity.kt` — hosts `bitlock/incoming_files`:
  copies a VIEW/SEND content URI into the cache dir via the
  content resolver and hands Dart the path. Never logs URIs.
- `app/pubspec.yaml` — version 0.2.1+3; add `share_plus ^11.1.0`
  (newer majors require a Dart SDK newer than the CI-pinned
  Flutter 3.35.7 toolchain carries).
- `docs/DEPENDENCIES.md` — share_plus row + note.
- `docs/DECISIONS.md` — new decision #17 (share message + landing
  page, direct file sharing, incoming-file intents, fragment
  exception note).
- `docs/supabase/SETUP.md` — "How sharing works" section in plain
  language: the three ways to send, what the recipient does, what
  the server sees, expiry/revoke behaviour.

## Tests

- Existing suites must stay green. Two existing expectations change
  with the UI contract and are updated with the reason recorded in
  the commit message: the create-share widget test pinned the raw
  `bitlock://…` text + "Copy link" button, which is exactly the
  output the owner reported as broken.
- New: `share_link_test.dart` (link building/parsing incl.
  negatives: foreign https host, empty token, garbage; header
  screening), create-share upload success/failure widget tests,
  received-screen acceptance of a landing URL and a bare code.
- Baseline before changes (2026-12-05, this machine): core
  `+43 ~1 -1` — the one failure is environmental
  (`large_streaming_test` needs a 512 MiB fixture; /tmp is a 512 MB
  tmpfs, "No space left on device"), not a code failure. App
  `+59: All tests passed!`, app analyze 25 info-level issues,
  core analyze clean.

## Acceptance commands

```bash
(cd packages/bitlock_core && dart analyze && dart test)
(cd app && flutter analyze && flutter test)
bash scripts/check_secrets.sh
```

Then push, read back CI + Build APK on the final head, and
download-verify the release APK (versionName 0.2.1, signer
SHA-256 starting 59f5d9ae).

## Risks / open questions

- GitHub Pages cannot be enabled through the connector: the page
  is committed under `docs/share/` and the report states the exact
  remaining step (Settings → Pages → main branch, `/docs` folder).
  The link is not claimed live until verified.
- Unverified https App Links (no assetlinks at the domain root —
  project Pages lives under `/BitLock/`) mean Android may open the
  landing page in the browser instead of the app; the page's
  "Open in BitLock" button is the reliable bridge, and the intent
  filter still lets the app be offered.
