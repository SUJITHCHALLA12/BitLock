# Phase 4 cloud-fix plan — cloud activation honesty + live contract proof

Started 2026-12-06 by the Phase 4 cloud-fix agent, on the owner's
instruction ("fix the cloud"). Baseline head: `9c6286b` (v0.2.1+3).

## Verified diagnosis going in (owner-side dashboard + SQL, 2026-12-06)

Against the live project (`bquamixuxosfbhqshkqg`):

- `storage.objects` in bucket `ciphertext`: **0 objects**.
- `public.ciphertext_objects`: **0 rows**.
- `auth.users`: **0 users** (the dashboard footer's "10 users
  (estimated)" is a stale estimate; the SQL count is 0).

Conclusion: no anonymous sign-in has **ever** succeeded from the
app. No backup or share upload has ever reached the server. The
0.2.1 APK binary does contain the `SUPABASE_URL` string and all
cloud code paths — so the gap is activation/contract, not presence.

## Activation-path trace (code, this repo)

- `Settings → Cloud` toggle (`settings_screen.dart`, `_cloudSection`)
  flips `BitLockSettingsData.cloudEnabled` (default **false**,
  persisted by `SettingsStore`). Its `onChanged` does nothing else:
  no sign-in attempt, no status.
- The only path to a session is `SupabaseRestClient.ensureSession()`,
  invoked lazily inside the first cloud action (backup / list /
  restore / share upload / share fetch) via `_send(authenticated:)`.
- Nothing anywhere shows connection state: no "connected / not
  connected", no account id, no last-backup record. A user can turn
  the toggle on, see the action tiles, and reasonably believe cloud
  is on while nothing has ever connected — and if they never tap an
  action, nothing ever will. Failure text exists only as a transient
  message from an action they must think to run.

## Work

1. **Live contract proof (before code changes).** Drive the real
   project with plain REST calls using the publishable key, exactly
   as the app does: anonymous signup (`POST /auth/v1/signup`),
   token refresh, index-row insert/list, storage upload/download
   under the owner folder, a share row + `fetch_share_object` RPC
   exercised by a **second** anonymous user (the real recipient
   path), and an unauthenticated public-URL probe of the bucket.
   Delete every test row/object afterwards; the only acceptable
   residue is the test anonymous auth user(s), reported plainly.
   Any failure is the diagnosis: fix the schema/app mismatch, with
   schema changes made in `docs/supabase/schema.sql` (idempotent)
   plus the exact SQL to re-run in the dashboard.
2. **Bucket privacy.** The schema creates `ciphertext` with
   `public = false`, but the dashboard check described the bucket
   as public and the schema insert is `on conflict do nothing` —
   if the bucket pre-existed as public, the schema never corrected
   it. Establish the truth with the unauthenticated probe (step 1);
   make the schema insert corrective (`on conflict … do update`)
   so re-running it forces the bucket private, and record the
   dashboard step if a live change is still needed.
3. **App fix — honest, self-establishing cloud state (v0.2.2+4).**
   - Turning Cloud ON triggers anonymous sign-in immediately and
     shows a live status line in Settings → Cloud: `Connecting…` /
     `Connected` / the exact error, with a retry affordance.
   - `CloudService.connect()` (new): verifies configuration, runs
     `ensureSession()`, and returns a typed status the UI renders.
     Session refresh is exercised by the same path.
   - "Back up now" verifies/refreshes the session first
     (`ensureSession` already does; the fix surfaces its result) and
     the success message carries the backup's file count, total
     size, and completion time; failures surface the server's error
     text, not a generic line.
   - Any defect the trace or live test finds in the
     sign-in/session/upload path is fixed in code.
4. **Tests** (existing fake-transport style, `app/test/`):
   - connect(): unconfigured → notConfigured status; successful
     signup → connected with the user id; server refusal → error
     status carrying the server message.
   - Settings widget test: toggling cloud on invokes the connect
     callback and renders Connecting… → Connected / error states.
   - Backup message includes count/size (existing coverage checked
     and extended where missing).
5. **Docs:** DECISIONS entry for the activation contract; SETUP.md
   updated where behaviour changed; this phase's report with the
   live-test transcript (statuses only, no tokens), §6 cross-check,
   and the exact remaining dashboard/phone steps.

## Files

- Create: `docs/PHASE_REPORTS/phase-4-cloud-fix-plan.md` (this file),
  `docs/PHASE_REPORTS/phase-4-cloud-fix-report.md`.
- Extend: `app/lib/data/remote/cloud_service.dart` (connect/status),
  `app/lib/main.dart` (connect callback + backup result message),
  `app/lib/features/settings/settings_screen.dart` (status line,
  toggle triggers connect, retry), `docs/supabase/schema.sql`
  (bucket privacy upsert), `docs/DECISIONS.md`, `docs/supabase/SETUP.md`,
  `app/pubspec.yaml` (0.2.2+4).
- Tests: extend `app/test/cloud_service_test.dart` /
  `app/test/settings_screen_test.dart` (or siblings as found).

## Acceptance

- `(cd app && flutter analyze)` — zero errors/warnings.
- `(cd app && flutter test)` — all pass, summary line recorded.
- `bash scripts/check_secrets.sh` — clean.
- Live REST transcript recorded in the report.
- CI + Build APK green on the final head (read back); release APK
  downloaded and signer-verified (SHA-256 begins `59f5d9ae`),
  versionName 0.2.2.

## Risks / open questions

- If anonymous sign-ups are disabled server-side, no app change can
  fix it from the phone alone: the fix then is the exact dashboard
  step, stated in the report, and the app's new error surface will
  say so on the device.
- The new-format publishable key (`sb_publishable_…`) behaves
  differently from the legacy anon JWT in some Supabase paths; the
  live test settles which paths, if any, break.
