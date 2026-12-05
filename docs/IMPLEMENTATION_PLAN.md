# Implementation Plan

## Current state (updated 2026-12-05)

BitLock lives at `SUJITHCHALLA12/BitLock` (this repository). The Phase 0
and Phase 1 gates are **closed** on recorded evidence (see the close-out
sections of `docs/PHASE_REPORTS/phase-0-report.md` and
`phase-1-report.md`): lockfiles committed, analyzers and suites green
locally and in CI, the reference-device KDF benchmark recorded
(Redmi 9i, avg ~5.8 s, decision F4 accepted), the 512 MiB slow test
passing on the Linux CI runner under a growth-above-baseline RSS bound,
and CI **Build APK** runs publishing `bitlock.apk` to the `latest`
release.

Phase 2 (local vault + secure viewer) is implemented: the full UI
(2026-10-27) is now wired to a real vault store over the Phase 1 core —
see `docs/PHASE_REPORTS/phase-2-report.md`. Remaining Phase 2 items are
the on-device acceptance run (needs the user's phone) and the stable
release-signing setup (DECISIONS #12; the Gradle side is in place, the
workflow keystore-restore step must be pasted in via the GitHub web
editor, and the user must create the keystore and add the secrets).

Phase 3 (local share packages) shipped on main as `198d7df`: sharing
works end to end with no backend — encrypted share packages under a
passcode or one-time token link, local grant records, on-device
redemption into the recipient's vault (DECISIONS #15; see
`docs/PHASE_REPORTS/phase-3-report.md`).

Phase 4 (zero-knowledge cloud layer) is implemented on main: an
optional Supabase backend that stores ciphertext only — vault backup
and restore of the vault's encrypted containers, and a share relay
for Phase 3 packages — behind per-install anonymous sign-in,
owner-only RLS, and a verifier-hash RPC for share fetch (DECISIONS
#16; schema and setup in `docs/supabase/`). The app side is complete
and the build passes with no cloud configuration; going live needs
the owner's Supabase project, the schema run, the two repository
secrets, and the workflow dart-define patch, all in
`docs/supabase/SETUP.md`. Live end-to-end verification against a real
project is BLOCKED on those owner steps (see
`docs/PHASE_REPORTS/phase-4-report.md`).

## Standing rules for any increment

- Never change the version 1 container format or a known-answer vector
  without the full stop-and-ask procedure in `AGENTS.md`.
- Preserve the AEAD, header-authentication, streaming, metadata
  privacy, failure-cleanup, and ciphertext-preservation contracts.
- Existing vault files must stay readable: any core change must keep
  every earlier version 1 container decryptable, proven by the
  unchanged vector suite plus the round-trip tests.
- App updates must install over previous builds (stable signing,
  DECISIONS #12) so vaults in app-private storage survive.

## Latest verification status (2026-12-05)

- Core: `dart analyze` → `No issues found!`; `dart test
  --exclude-tags slow` → `+34 ~1: All tests passed!`; vectors `+5`.
- CLI: 3 MiB round trip byte-identical; tamper and wrong password exit
  3 with no output or `.part` leftovers.
- Secret scan passes via `rg` and fails closed (exit 2) with no
  working scanner.
- App: verified through CI (`flutter-app` job). Note the job failed in
  scheduled runs #30–#32 on code unchanged since the green push run
  #23 — under investigation independently of the Phase 2 increment.
- No Android device is connected in the authoring environment, so the
  on-device KDF measurement for any *new* device and the Phase 2
  on-device acceptance remain the user's to run.
