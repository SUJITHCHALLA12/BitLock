# Architecture decisions

Defaults below are the Section F project decisions. Status describes whether a decision has been validated in this repository, not whether every associated feature is implemented.

| # | Decision | Default | Status | Rationale |
|---|---|---|---|---|
| 1 | Knowledge model | E2EE; managed server-side rendering is separate and opt-in in Phase 7 | Accepted | The server should store ciphertext only by default. |
| 2 | Recipient app requirement | No for external clients in the Phase 7 web viewer; internal users use the app | Accepted | External access should not require an install. |
| 3 | Recovery | Show a recovery key once at vault creation and for each E2EE file; without it, recovery is not possible | Accepted | Make key-loss consequences clear while allowing a second wrapper. |
| 4 | Argon2 parameters | 64 MiB, t=3, p=2; configurable after benchmark | Accepted 2026-10-11: keep 64 MiB / t=3 / p=2; user chose stronger brute-force resistance over faster unlock | ~5.8 s per unlock on entry-level hardware (Redmi 9i) accepted as the cost of the stronger setting. |
| 5 | PDF library | pdfx | Accepted | Open-license default; exact package license confirmed MIT at the Phase 2 dependency review (2026-10-17) and recorded in `docs/DEPENDENCIES.md` (2026-12-05). |
| 6 | Office rendering | Off; optional server rendering in Phase 5 with documented E2EE conflict | Accepted | Avoid sending E2EE plaintext to a renderer by default. |
| 7 | Product name | “BitLock” is a working name only | Pending clearance | Check trademark, Play Store, and domain availability before publication. |
| 8 | Multi-device conflicts | Append-only versions with owner-resolved branches | Accepted | Avoid silent replacement and preserve history. |
| 9 | Version signing keys | On-device Ed25519, Keystore-wrapped; publish public key | Accepted | Keep signing private keys on owner devices. |
| 10 | Managed key provider | Stub only until a KMS is chosen | Accepted | Avoid committing to a provider before requirements are known. |
| 11 | Vault metadata at rest (Phase 2) | No plaintext file metadata at rest: names, sizes, and timestamps live only inside each container's encrypted metadata; on-disk container names are random IDs; the audit log stores entry IDs (resolved to names in memory after unlock only) | Accepted 2026-12-05 (implementing agent, per the core's metadata-privacy contract) | Preserves the Phase 1 metadata-privacy contract end to end; the pre-unlock file list stays empty by design. Revisit only with an explicit user decision. |
| 12 | Release signing | One stable upload keystore for every distributed build; CI restores it from repository secrets (`KEYSTORE_BASE64`, `STORE_PASSWORD`, `KEY_ALIAS`, `KEY_PASSWORD`); debug signing is a local-only fallback | Accepted 2026-12-05 | Android installs updates only over an identical signature, and the vault lives in app-private storage: an ephemeral/debug signature forces uninstall-and-wipe on every build, orphaning user vaults. |

## Phase 1 benchmark

Measured 2026-10-11 on the user's physical Android device via the temporary
in-app benchmark screen (3x `deriveKeys` with default `KdfParams` per session,
timed on-device, app built from main @ 8764d6bc via `flutter run` in debug).
Three sessions, nine runs total:

- Session 1: 5605 / 5258 / 5022 ms (avg 5295 ms)
- Session 2: 8549 / 5690 / 6698 ms (avg 6979 ms)
- Session 3: 5526 / 4970 / 4949 ms (avg 5148 ms)
- Overall: ~5.0–8.5 s per derivation, averaging ~5.8 s

Device: Redmi 9i (M2006C3LII), MediaTek Helio G25 — entry-level hardware, which explains the slow pure-Dart Argon2id. Android version: not recorded.

Finding: the default 64 MiB / t=3 / p=2 parameters take ~5–8 s per derivation on
this device — roughly 5–8x over the 0.5–1 s target. First runs of a session skew
higher (cold start); settled runs sit near ~5 s. Tuning decision pending user call:
keep the stronger defaults (slow ~5 s unlock) or reduce parameters toward the target
(faster unlock, less brute-force resistance).

Decision 2026-10-11: KEEP the defaults. The user reviewed the ~5.8 s average and chose
not to tune down. F4 is now Accepted.
