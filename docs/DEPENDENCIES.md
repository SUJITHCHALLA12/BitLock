# Dependency licenses

Direct dependencies currently declared for `bitlock_core`:

| Package | Purpose | License | Version constraint | Lockfile |
|---|---|---|---|---|
| cryptography | AES-GCM, HKDF, HMAC, Argon2id and later Ed25519 | Apache-2.0 | `^2.9.0` | Not generated; Dart SDK unavailable |
| lints | Dart analysis rules | BSD-3-Clause | `^5.0.0` | Not generated; Dart SDK unavailable |
| test | Dart unit testing | BSD-3-Clause | `^1.25.0` | Not generated; Dart SDK unavailable |

The Flutter package declares Flutter SDK, `flutter_lints`, and `flutter_test`. The exact resolved versions and transitive licenses must be captured in the package lockfiles when dependency resolution is run. Review licenses again before shipping. Package license listings: [cryptography](https://pub.dev/packages/cryptography), [lints](https://pub.dev/packages/lints), and [test](https://pub.dev/packages/test).

## App dependencies (Phase 2, added 2026-12-05)

Direct dependencies declared for the Flutter app (`app/pubspec.yaml`):

| Package | Purpose | License | Version constraint |
|---|---|---|---|
| bitlock_core | In-repo encryption/container core (path dependency) | Project license | `path: ../packages/bitlock_core` |
| pdfx | Renders decrypted PDF pages from in-memory bytes in the viewer (decision F5; license confirmed MIT on 2026-10-17) | MIT | `^2.6.0` |
| file_picker | System (SAF) file picker for the add-file flow; the picker stays behind the import screen's callback | MIT | `^8.1.2` |
| path_provider | Locates the application documents directory that roots the vault store | BSD-3-Clause | `^2.1.0` |
| crypto | SHA-256 for the audit log's hash chain | BSD-3-Clause | `^3.0.3` |
| http | HTTP client for the Phase 4 Supabase REST layer (auth, storage, PostgREST, one RPC) | BSD-3-Clause | `^1.6.0` |
| share_plus | Platform share sheet for sending the encrypted share package as a document attachment (Phase 4 share fix) | BSD-3-Clause | `^11.1.0` |

Phase 4 share-fix note (2026-12-05): `share_plus` is the standard share-sheet plugin; no existing dependency can fire an Android SEND intent with a file attachment (file_picker only picks). Version 11.1.0 is pinned by the constraint because 12.x requires a Dart SDK newer than the CI-pinned Flutter 3.35.7 toolchain carries. Only `SharePlus.instance.share` with an `XFile` is used; the shared bytes are always the encrypted package.

Phase 4 note (2026-12-05): `http` was chosen over the `supabase_flutter` SDK deliberately (DECISIONS #16). The cloud layer needs only anonymous auth, object storage, table reads/writes, and one RPC; plain REST over `http` keeps the dependency surface to a single small package instead of the SDK's transitive tree (realtime, storage and auth clients, platform plugins), and every request the app makes stays visible in one auditable client. No existing dependency could serve: the app previously made no network calls at all. Exact resolved version is pinned in `app/pubspec.lock`.

Exact resolved versions are pinned by `app/pubspec.lock` when `flutter pub get` runs; review the lockfile diff whenever a constraint changes.

## Android dependencies (format v2, added 2026-12-18)

Direct dependencies declared for the Android app
(`app/android/app/build.gradle`):

| Package | Purpose | License | Version | Last release date |
|---|---|---|---|---|
| androidx.biometric:biometric | BiometricPrompt with a CryptoObject bound to the Keystore vault-DEK wrapping key (issue #12) | Apache-2.0 | 1.1.0 (2021-01-27) | 2026-12-02 (1.4.0) |

Why not an existing dependency: no current dependency can drive
a `BiometricPrompt` with a `CryptoObject`; `local_auth` was
rejected in the design doc because its prompt is not
cryptographically bound to key release. 1.1.0 is the stable
AndroidX release line compatible with the project's compile
SDK; it pulls `androidx.fragment` transitively, which is also
why `MainActivity` now extends `FlutterFragmentActivity`.
