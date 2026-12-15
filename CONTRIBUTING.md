# Contributing to BitLock

Thanks for helping. BitLock is a zero-trust file protection platform: a
pure Dart encryption core (`packages/bitlock_core/`), an Android-first
Flutter app (`app/`), and a Supabase backend (`backend/supabase/`) that
only ever stores ciphertext. Because this is security software, some
rules below are stricter than a typical app repo — please read them
before opening a pull request.

[`AGENTS.md`](AGENTS.md) is the full working agreement for humans and AI
agents in this repository. This file is the short version for getting
set up and shipping a change.

## Prerequisites

- Git
- Dart SDK (stable) — for `packages/bitlock_core`
- Flutter SDK (stable) with the Android toolchain — for `app/`
  (run `flutter doctor` and fix anything it flags for Android)

Each Dart package has its own `pubspec.yaml` and lockfile; there is no
workspace-level install step.

## Clone and set up

```bash
git clone https://github.com/SUJITHCHALLA12/BitLock.git
cd BitLock

# Core library
cd packages/bitlock_core
dart pub get
dart analyze
dart test
cd ../..

# Android app
cd app
flutter pub get
flutter analyze
flutter test
cd ..
```

The core test suite excludes slow large-file tests by default in CI;
run them explicitly with `dart test --tags slow` in
`packages/bitlock_core` when your change touches streaming or chunking.

You can also try the core CLI:

```bash
cd packages/bitlock_core
dart run bin/bitlock_cli.dart encrypt <input> <output.bitlock>
dart run bin/bitlock_cli.dart decrypt <input.bitlock> <output>
```

Before submitting, run the repository secret scan from the root:

```bash
bash scripts/check_secrets.sh
```

## Project layout

- `packages/bitlock_core/` — pure Dart crypto, container format, policy
  evaluation, audit hash chain, and the CLI. **No Flutter imports.**
- `app/` — Flutter Android app (vault, viewer, sharing, lock
  management). Widget tests in `app/test/`, integration tests in
  `app/integration_test/`.
- `backend/supabase/` — schema, row-level security, storage, and edge
  functions.
- `docs/` — threat model, security model, container format
  (`docs/FORMAT.md`, the source of truth for bytes), decisions, and
  phase reports.

## Making a change

1. Open or find an issue first for anything non-trivial, so the design
   can be agreed before code is written. Security-boundary changes
   (key handling, container format, trust assumptions) always need an
   issue and a docs update.
2. Branch from `main`; do not commit directly to `main`.
3. Keep changes small and reviewable — one logical change per commit.
   Commit subjects are concise and imperative, optionally scoped, for
   example `core/format: reject jsonLen > 16 KiB`.
4. Add or update tests for behavior changes. Crypto and format changes
   need negative tests too (tampering, wrong key/password, truncation
   must fail), and known-answer vectors must not change silently — a
   changed vector means a format change, so stop and raise it in the
   issue.
5. Run analysis and the relevant tests before pushing (commands
   above), plus the secret scan. CI runs the same checks on every
   pull request: `bitlock-core`, `flutter-app`, and
   `secrets-hygiene` jobs must be green.

## Code style

- Follow `.editorconfig`: UTF-8, LF line endings, two-space indent,
  final newline. `dart format` output is the norm.
- Analyzer rules live in each package's `analysis_options.yaml`; zero
  errors and zero warnings is the bar. Do not silence the analyzer
  with `// ignore:` to get a change through — fix the cause or raise
  it in the issue.
- Dart files are `snake_case.dart`, types `UpperCamelCase`, members
  `lowerCamelCase`.
- Keep diffs minimal: no drive-by reformatting of unrelated code.

## Security rules (non-negotiable)

- Use only the `cryptography` package primitives already in the core
  (AES-256-GCM, HKDF-SHA256, HMAC-SHA256, Argon2id, Ed25519). Never
  write your own cipher, mode, KDF, MAC, or padding scheme.
- Randomness only from `Random.secure()` (or the package CSPRNG) —
  never `Random()` for keys, nonces, salts, IDs, or tokens. Nonces
  are never reused under the same key.
- Passwords are never used directly as keys:
  Argon2id → HKDF → KEK → wraps the per-file DEK.
- Never commit or log secrets: no passwords, keys, tokens, or
  plaintext content in code, logs, exceptions, filenames, URLs, or
  test fixtures. Test data must be synthetic.
- Tampering, a wrong password, or a failed MAC/AEAD check must throw
  `BitlockIntegrityException` with a generic message and never emit
  partial plaintext. Never add self-destruct or data-wiping behavior
  in response to failed logins or tampering.
- Honest claims only: do not write "unhackable", "impossible to
  copy", "screenshot-proof", or "guaranteed secure" in code, UI, or
  docs. Any UI security status must be backed by a real check.
- New dependencies need an entry in
  [`docs/DEPENDENCIES.md`](docs/DEPENDENCIES.md) (purpose, license,
  last release date, why not an existing dependency).
- Changing the container format requires updating
  [`docs/FORMAT.md`](docs/FORMAT.md), the known-answer vectors, and
  the tests in the same pull request.

## Pull requests

Use the pull request template — it asks for a summary, the linked
issue, validation commands and results, and security/format impact.
Include screenshots for visible app changes. Link issues with
`Closes #N` only when the pull request fully resolves them.

## Reporting bugs and security issues

Use the bug report template for functional bugs. Do **not** put real
vault passwords, keys, share links/passcodes, or private file contents
in an issue — reproduce with synthetic data.

For a suspected security vulnerability, do not open a public issue
with exploit details. Contact the maintainer privately first (see
[`SECURITY.md`](SECURITY.md) and the threat model in
[`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md) for what BitLock does
and does not claim to protect against).
