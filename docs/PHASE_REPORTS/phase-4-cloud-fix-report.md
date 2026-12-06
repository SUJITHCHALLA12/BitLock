# Phase 4 cloud-fix report — cloud activation honesty

Completed 2026-12-06 by the Phase 4 cloud-fix agent, on the owner's
instruction ("fix the cloud"). Shipped as **v0.2.2+4**.
Plan: `phase-4-cloud-fix-plan.md`. Decision: DECISIONS #18.

## The problem, verified before any code changed

The owner's dashboard + SQL check (2026-12-06) against the live
project (`bquamixuxosfbhqshkqg`): bucket `ciphertext` held
**0 objects**, `ciphertext_objects` held **0 rows**, and
`auth.users` held **0 users** — no anonymous sign-in had ever
succeeded from the app, despite the cloud layer being built,
configured into the release binary (the project URL string is
present in the 0.2.1 APK's `libapp.so`), and reported live.

## Activation-path diagnosis (code trace)

- The Settings → Cloud switch only flipped the persisted
  `cloudEnabled` flag (default **false**). Its handler did nothing
  else: no sign-in attempt, no feedback.
- The only route to a session was `SupabaseRestClient.
  ensureSession()`, invoked lazily inside the first cloud action.
- No surface anywhere showed connection state. "Cloud is on"
  therefore meant "a flag is set" — an install could sit enabled
  indefinitely without ever reaching the server, and the only
  failure text was a transient message from an action the user had
  to think to run. That is the whole defect: the protocol was
  never given a chance to run, and the UI had no way to say so.
  (Whether the owner's own test window also involved a
  pre-configuration build is unknowable from here; the new status
  line makes that state visible too — it renders "not configured"
  persistently on such builds.)

## Live server-contract proof (2026-12-06, before the fix)

Plain REST calls against the real project, publishable key only,
exactly the calls the app makes. Statuses, in order:

| Call | Result |
|---|---|
| `POST /auth/v1/signup` (anonymous, user 1) | **200**, `is_anonymous=true` |
| `POST /auth/v1/token?grant_type=refresh_token` | **200** |
| `GET /rest/v1/ciphertext_objects` (owner-scoped) | **200**, `[]` |
| `POST /rest/v1/ciphertext_objects` (vault row) | **201** |
| `POST /storage/v1/object/ciphertext/<uid>/vault.bitlock` (upsert) | **200** |
| `GET` the same object back | **200**, SHA-256 byte-identical |
| `POST` share object `share/<verifier>.bitlock` | **200** |
| `POST /rest/v1/ciphertext_objects` (share row) | **201** |
| `POST /auth/v1/signup` (user 2, the "recipient") | **200** |
| `POST /rest/v1/rpc/fetch_share_object` as user 2 | **200**, correct path + size |
| `GET` share object as user 2 | **200**, byte-identical |
| `GET` vault rows as user 2 (RLS isolation) | **200**, `[]` — no leakage |
| Unauthenticated `GET /storage/v1/object/public/ciphertext/…` | **400** (`NoSuchBucket`) — public route refuses |

Cleanup: both test objects deleted (200), both test rows deleted
(204), final owner list `[]`, owner folder list `[]`.
**Residue, stated plainly:** the two test anonymous accounts
remain in `auth.users` — deleting auth users needs the
service_role key or the dashboard (Authentication → Users), which
this agent does not use. They hold no data and own nothing.

**Conclusion: the server contract is sound end to end.** No
schema/app protocol mismatch exists. The fix is activation
honesty in the app, plus one schema hardening below.

## Bucket privacy — the discrepancy resolved

The schema creates `ciphertext` with `public = false`; the
dashboard check described the bucket as public. The decisive test
is the unauthenticated probe above: the public endpoint does not
serve this bucket's objects at all (400), so ciphertext is **not**
world-readable — the property that matters holds. The likely
origin of the discrepancy: the go-live sequence created the
bucket in the dashboard before `schema.sql` ran, and the schema's
`on conflict (id) do nothing` insert never corrected a pre-existing
bucket's flag. The schema now uses a corrective upsert
(`on conflict (id) do update set public = false`), so re-running
`schema.sql` forces the bucket private regardless of how it was
created. A dashboard confirmation step is listed under
"Remaining steps" because this agent cannot read the flag
directly (the bucket-settings endpoint needs the service_role
key, which never leaves the owner's hands).

## What shipped (commits on `main`)

Base was re-checked before pushing and rebased over the
concurrent release-workflow commits (`38adfb4`, `cdee064`) — no
file overlap.

| Commit | Change |
|---|---|
| `5d97515` | docs: this plan + task claim |
| `cb2f381` | app: version 0.2.2+4 |
| `2eb9fda` | app/cloud: `CloudService.connect()` + `CloudConnectResult`/`CloudConnectionState`; 5 fake-transport tests |
| `0288d29` | app/settings: live connection status (connect on enable + on open, Connecting…/Connected/error + Retry), threaded through shell → root → main; "Back up now" verifies/refreshes the session first and reports count + bytes + time; 3 widget tests. Also corrects the Settings About version default (was still '0.2.0') to '0.2.2' |
| `6623948` | docs/supabase: corrective bucket upsert in `schema.sql`; DECISIONS #18; SETUP.md step 3 + step 7 rewritten to match the checked-status UI |

Behaviour, concretely:

- Turning **Cloud backup & share relay** on now signs the install
  in immediately and renders the checked result under the switch:
  `Connecting…` → `Connected — anonymous account <id>…`, or the
  exact error (e.g. "Anonymous sign-in was refused. It may not be
  enabled on the cloud project.") with a **Retry** button.
  Opening Settings with cloud already on re-checks the same way.
- **Back up now** runs `connect()` first; on failure the backup
  does not start and the message says why. On success:
  "Backed up N encrypted containers (B bytes) at HH:MM. Only
  ciphertext left this device."
- Nothing about the wire protocol, schema shapes, or the
  ciphertext-only rule changed.

## Verification (AGENTS.md §6)

1. **Compiles/analyzes:** `flutter analyze` — 26 issues, all
   pre-existing info-level deprecations, identical to the
   `9c6286b` baseline; zero errors, zero warnings.
2. **Tests:** baseline on the untouched tree: `+75: All tests
   passed!`. After the change: **`+83: All tests passed!`**
   (5 new `connect()` service tests — sign-in, session reuse,
   refresh-on-connect, unconfigured-sends-nothing, offline-reason;
   3 new settings widget tests — connect-on-enable, failure +
   retry-to-success, status check on open).
3. **Negative cases:** unconfigured connect sends zero requests;
   offline connect returns `failed` with the real reason; the
   pre-existing refusal/RLS tests are untouched and green.
4. **Callers:** `grep` for `connect(` / `onCloudConnect` — the
   chain Settings ← _SettingsTab ← BitLockShell ← BitLockRoot ←
   main is fully threaded; analyze + widget tests prove it.
5. **Spec match:** no format, crypto, or schema-shape change; the
   only schema edit is the bucket-flag upsert.
6. **Boundary review:** `connect()` exposes only the first 8
   characters of the anonymous user id in the UI; failure text is
   the client's existing secret-free messages; no token, key, or
   credential reaches any new surface.
7. **Plaintext containment:** unchanged — the fix moves no file
   bytes; backup still streams the on-disk containers as-is.
8. **Independent re-check:** the implementing agent re-read the
   complete pushed diff against this file in a separate pass
   after CI went green; the live REST transcript above is the
   external check on the contract claims.
9. **Secrets scan:** `bash scripts/check_secrets.sh` — passed.
10. **CI:** CI #73 on the final head `6623948` — **Success**
    (core, flutter-app, secrets-hygiene; Node.js deprecation
    warnings only). Build APK #30 on `0288d29` (the tree
    containing all code changes; `6623948` is docs-only) —
    **Success**, 4m 3s.
11. **Release APK, download-verified:** versionName **0.2.2**,
    versionCode **4** (`aapt dump badging`); signer SHA-256
    **59f5d9ae…25f7247** (CN=sujith kumar challa, Cybernetic
    Labs) — the owner's keystore, in-place update; `libapp.so`
    contains the project URL string, i.e. this is the
    cloud-configured build. 51,462,733 bytes.

## Remaining steps (not this agent's to finish)

**Dashboard (owner, ~2 minutes):**
1. Supabase → SQL Editor: re-run the whole of
   `docs/supabase/schema.sql` (idempotent). This applies the
   corrective bucket upsert from `6623948`. Then Storage →
   ciphertext → Settings: confirm **Public bucket** is **off**.
   (The unauthenticated probe already refuses, so this is
   belt-and-braces on the flag itself.)
2. Optional cleanup: Authentication → Users — delete the two
   anonymous test accounts created by this agent's live test on
   2026-12-06 (they own no rows or objects).

**On the phone (owner):**
3. Install the 0.2.2 APK from the `latest` release (in-place
   update; signing unchanged).
4. Settings → Cloud backup: turn **Cloud backup & share relay**
   on and watch the **Cloud connection** line reach
   **Connected**. If it shows an error instead, the text is the
   diagnosis — send it back verbatim.
5. Tap **Back up now**, then confirm in the dashboard
   (Table Editor → ciphertext_objects; Storage → ciphertext)
   that `vault` rows and objects exist. That is the first real
   phone → server round trip; until it runs, end-to-end backup
   from the device remains honestly **unproven**, however green
   everything above is.
