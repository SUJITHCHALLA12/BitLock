# Phase 4 share-fix — report (2026-12-05)

Owner's on-device report: (1) a created share's `bitlock://share/…`
link, sent to someone (e.g. via WhatsApp), arrived as plain text
and did not open; (2) "Upload for recipient" was opaque — he could
not tell how it works or whether it worked. Follow-up requirement
in the same release: direct file sharing — send the encrypted
package itself as an attachment through the share sheet, and let a
received `.bitlock` attachment open in BitLock.

Plan: `phase-4-share-fix-plan.md`. Final head after this report:
see git log (code head `ee1aecd`, docs head `cdbd882`).

## Diagnosis (with evidence)

**The dead link.** `ShareStore.createShare`
(`app/lib/data/local/share_store.dart`) returns
`bitlock://share/<token>` (or `…/<grant-id>` for passcode
shares); `CreateShareScreen` showed that raw string as text with
a Copy button. No https URL existed anywhere: `grep -rn "https"`
over the share flow found only the Received screen's permissive
input check, `DeepLinkService.isShareLink` accepted only the
`bitlock` scheme, and the manifest declared only that scheme.
Messaging apps auto-linkify http(s) URLs only, so the sent link
was dead text — and even a tappable link is only the *key*: the
recipient also needs the package (file hand-off or cloud
upload), which nothing in the shared text explained.

**Upload for recipient — trace.** Client vs
`docs/supabase/schema.sql`, checked line by line:

- Upload path `share/<sha256-hex>.bitlock`
  (`CloudService.uploadSharePackage`) matches the storage
  insert policy's name shape and the RPC's returned path.
- Index insert fields (`id, owner_id, kind, label, size_bytes,
  verifier_hash, expires_at`) match the table and its kind-shape
  CHECKs; share rows carry `label = null`, `verifier_hash` set.
- Fetch: `SupabaseRestClient.fetchShareObject` POSTs
  `rpc/fetch_share_object` with `p_object_id` / `p_verifier_hash`
  — the function's exact parameter names; it reads
  `storage_path` / `size_bytes`, the function's exact outputs.
- Token shares pass the share token as the relay credential (so
  the code fetches *and* opens); passcode shares pass none, so
  the service generates a separate 256-bit relay token and the
  passcode hash is never the cloud capability. Share-code
  format/parse (`CloudShareCode`) round-trips.

So the wire protocol was sound; the defect was in the app layer:
`_uploadShareForRecipient` (main.dart) returned a bare `null`
for *every* failure — cloud off in Settings (`cloudEnabled`
defaults to false, and the button is offered whenever the build
is merely *configured*), network errors, and server refusals
alike — and the screen collapsed all of them into one generic
sentence. The owner could not distinguish "you never switched
cloud on" from "the upload failed".

**Direct file sharing.** No share-sheet usage and no
incoming-file handling existed: MainActivity hosted only the
deep-links channel; the manifest had no VIEW/SEND file filters.

## What was built

- **`ShareLinks`** (`app/lib/app/share_link.dart`): the single
  builder/parser. Share output is now a message — the https
  landing link (`https://sujithchalla12.github.io/BitLock/share/#<value>`,
  value in the fragment, which browsers never send to the
  hosting server), the plain code, and instruction lines
  including the attachment path. `valueFrom` accepts the
  bitlock link, the landing URL (fragment or trailing segment),
  or a bare typed code, and rejects foreign hosts
  (`https://example.com/share/abc` stays invalid, as the existing
  test pins). Cloud codes get their own message shape.
- **Landing page** (`docs/share/index.html`): static, no network
  calls, reads the fragment locally; shows the code with a copy
  button, an "Open in BitLock" button (`bitlock://` link), and
  a no-BitLock note. Committed for GitHub Pages from the `docs/`
  folder — **not yet live** (see Open items).
- **App link handling**: `DeepLinkService` delegates to
  `ShareLinks`; the manifest gains an https intent filter for
  the landing host/path; the Received screen accepts link,
  landing URL, or bare code, and `_redeemPackage` extracts the
  credential through `ShareLinks`. Routing still only prefills —
  never auto-redeems (DECISIONS #15 behaviour preserved).
- **Honest upload**: `ShareUploadResult` (share_models.dart)
  carries the code or the specific reason; main.dart now
  distinguishes unavailable / not configured / cloud off in
  Settings / `CloudException.message` / network. The create
  screen shows three explicit states — uploading (progress +
  "the code appears when the upload finishes; until then this
  share is not fetchable"), uploaded (green check, code, fetch
  instructions, copy message/code), failed (the exact reason +
  "Try upload again").
- **Direct file sharing**: "Share file via…" on the create
  screen copies the *encrypted* package to the cache dir
  (`<display name>.bitlock`, matching the folder hand-off) and
  fires the share sheet via share_plus 11.1.0 with the share
  message as accompanying text. Receiver side: manifest
  VIEW (content/file) + SEND filters for
  `application/octet-stream`; `MainActivity` copies the incoming
  stream to cache and hands Dart the path over
  `bitlock/incoming_files`; `IncomingFileService` + the shell
  route it to the Received tab preselected, after the same
  header screen (magic + version) the cloud restore path uses —
  a non-BitLock file gets a plain refusal, not a "wrong
  passcode". Redemption itself is the unchanged local flow.
- **Docs**: SETUP.md gains a plain-language "How sharing works"
  section (the three hand-offs, what the recipient does, what
  the server sees, expiry/revoke); DECISIONS #17 records the
  hand-off shapes and their limits; DEPENDENCIES.md records
  share_plus.

## Verification (real output)

Baseline before changes: core `+43 ~1 -1` (the −1 is
environmental: `large_streaming_test` needs a 512 MiB fixture
and this machine's /tmp is a 512 MB tmpfs — "No space left on
device"); app `+59: All tests passed!`; app analyze 25
info-level issues.

After changes, locally:

- Core: `dart analyze` — No issues found. `dart test` —
  `+43 ~1 -1`, the identical environmental failure; no core
  code was touched.
- App: `flutter analyze` — 26 issues, all info-level (25
  baseline + 1 of the same pre-existing deprecation class in
  the new test file); zero errors, zero warnings.
- App: `flutter test` — **`+75: All tests passed!`** (59
  baseline + 16 new: ShareLinks building/parsing incl.
  negatives, header screening, upload success/failure widget
  states, Received acceptance of a landing URL and a bare code,
  incoming-package preselect). One existing expectation was
  updated — the create-share test pinned the raw `bitlock://`
  result text, which is precisely the output the owner reported
  as broken; the commit message records this.
- Kotlin: a local kotlinc pass shows no errors beyond the
  missing-androidx classpath artifact that fires identically on
  the untouched original file; the CI Gradle build (below) is
  the definitive compile check and it passed.
- `scripts/check_secrets.sh` — passed; AGENTS.md §7 grep —
  clean.

CI read-back (GitHub Actions API):

- CI on final code head `ee1aecd`: **success** (run 47546729000);
  CI on final docs head `cdbd882`: **success** (run 47546779526).
  (Two intermediate batched-push commits showed CI failure —
  the expected mid-batch states before all files landed; both
  are superseded by the green runs above.)
- Build APK on `ee1aecd` (the last `app/**` commit; the docs
  head does not retrigger it by the workflow's path filter):
  **success** (run 47546729043).
- Release APK download-verified from `releases/latest`:
  51,462,733 bytes; `aapt` badging — package
  `com.sujithchalla.bitlock`, **versionName 0.2.1,
  versionCode 3**; `apksigner` — signer SHA-256
  `59f5d9ae264130eb5e7a71c8767b1102de8e1cb1546843e6f5358c92825f7247`
  (the owner's keystore; in-place update preserved).

## §6 cross-check

1. Compiles/analyzes: yes — CI + local, above.
2. Tests pass: app +75 all; core unchanged (environmental −1
   pre-existing, recorded at baseline).
3. Negative cases: foreign-host and malformed links rejected,
   wrong magic/version headers rejected, upload failure states —
   all tested.
4. Callers: `grep -rn` for the changed signatures
   (`onUploadForRecipient`, `isShareLink`, `_redeemPackage`)
   — all callers updated and covered by the suite; shell/root
   forwarding added in mirror of the existing shareLink path.
5. Spec match: no format, crypto, or schema change; the cloud
   wire protocol was verified against schema.sql, not altered.
6. Boundaries: value length capped in `ShareLinks`; incoming
   files screened before routing; cache copies are ciphertext.
7. Plaintext containment: the share sheet and intents carry the
   encrypted package only; the credential appears only in the
   share message the owner deliberately sends, and in the
   landing URL's fragment (never transmitted to a server).
8. Independent re-check: performed by the parent agent's review
   of this report against the diff (parent to countersign).

## Open items (not this agent's to finish)

- **GitHub Pages is not enabled**: the landing page is
  committed at `docs/share/index.html` but
  `https://sujithchalla12.github.io/BitLock/share/` returns
  404 today (verified by fetch). One-minute browser step:
  repo **Settings → Pages → Build and deployment → Source:
  Deploy from a branch → Branch: `main`, folder `/docs` →
  Save**. Until then the https link in share messages lands on
  a 404; the code in the same message works regardless.
- **Live cloud round trip**: still untested against the real
  Supabase project from a device (Phase 4's BLOCKED item
  stands); the client/schema contract is verified statically
  and by the fake-transport suite.
- On-device checks for the owner: send a share message to a
  second phone (link tap → landing page → Open in BitLock),
  attach the package via "Share file via…" and open it with
  BitLock on the other phone, and run one upload/fetch round
  trip with cloud enabled in Settings.
