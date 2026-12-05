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
| 13 | Rename (Phase 2 addendum) | Rename rewrites only the container's encrypted metadata record under the same DEK (fresh nonce, same AAD); header and data-chunk bytes are copied verbatim and the result is re-authenticated before it replaces the live container | Accepted 2026-12-05 (implementing agent, per task scope) | The name lives only in the metadata record, so re-encrypting data would add a full decrypt/re-encrypt cycle (and a second failure surface) for zero security gain. Rename authenticates header + metadata — the `readContainerInfo` contract — and never the chunk chain, so a chunk-tampered container renames but still fails closed on read; rename cannot launder damaged ciphertext. Format v1 untouched. |
| 14 | Large-file viewing (Phase 2 addendum) | Entries up to 64 MiB decrypt in memory; larger entries decrypt through the core's streaming path to a randomly named temp file in app-private `vault/view-tmp/`, deleted when the viewer closes and swept on lock and on app start | Accepted 2026-12-05 (implementing agent, per task scope) | Holding an unbounded plaintext in memory is not viable on entry-level hardware. The temp file is plaintext on disk only for the viewing session, in app-private storage (excluded from backup), under a name that carries no file metadata; `decryptFile` installs it only after full verification, so a failed open leaves nothing behind. |
| 15 | Local share packages (Phase 3) | Sharing works without any backend: creating a share re-encrypts the entry with the core's password-based container under a share credential (the owner's passcode, or a random 256-bit token shown once as the `bitlock://share/<token>` link), persists the grant locally with only the credential's SHA-256 hash kept, and the recipient redeems by picking the package file and supplying the credential, which decrypts on-device and imports into their vault. Expiry, revocation, and access limits are enforced when redemption happens on a device holding the grant record | Accepted 2026-12-05 (implementing agent, on the owner's direct order to fix sharing; see `docs/PHASE_REPORTS/phase-3-plan.md`) | The Supabase backend the Phase 2 UI copy assumed was never built (empty reserved directories, no project or credentials) and cannot be created without an external account. Stated limits of the local model: a package already sent cannot be recalled — revocation deletes the owner's kept copy and blocks redemption through the owner's record only; view-only is advisory once a recipient imports a package into their own vault. Server-mediated sharing stays future work if the owner ever provides a backend. |
| 16 | Zero-knowledge cloud layer (Phase 4) | Optional Supabase layer that only ever holds ciphertext: vault backup uploads the vault's encrypted containers byte-for-byte, and the share relay stores Phase 3 packages byte-for-byte. Server-side state is limited to opaque UUIDs, byte sizes, timestamps, container file names (random IDs), and — for shares — the SHA-256 verifier hash of the fetch credential; no plaintext, password, key, or plaintext file metadata ever leaves the device. Access is by per-install anonymous sign-in with owner-only Row Level Security; share fetch goes through a narrowly-scoped security-definer RPC that returns a storage path only when id + verifier hash match and the share is unrevoked and unexpired (the package stays encrypted; the credential remains the capability, exactly as in #15). The client is plain REST over `http` — no supabase_flutter — and configuration comes only from `--dart-define SUPABASE_URL / SUPABASE_ANON_KEY`, never from committed values; without the defines every cloud feature shows an honest not-configured state. Schema and owner setup live in `docs/supabase/` | Accepted 2026-12-05 (implementing agent, on the owner's direct order to create the Supabase database layer; see `docs/PHASE_REPORTS/phase-4-plan.md`) | Plain REST keeps the dependency surface minimal and auditable: the app needs auth, storage, PostgREST, and one RPC — no realtime, no code generation. Stated limits, also in `docs/supabase/SETUP.md`: backups are tied to the install's anonymous account, so wiping app data loses backup access (the vault password still gates all decryption); the service operator can observe object sizes and timestamps; Supabase storage cannot distinguish listing from download under `share/`, so any signed-in user could enumerate share object names — the names are SHA-256 hashes of 256-bit credentials and the objects are ciphertext; revocation cannot recall a package a recipient already downloaded (the #15 limits are unchanged). |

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
