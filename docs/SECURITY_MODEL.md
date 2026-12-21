# Security model

BitLock defaults to end-to-end encryption (E2EE): a client encrypts file contents and the server stores ciphertext, metadata needed to route and authorize objects, and wrapped keys. In E2EE mode, the server does not receive plaintext file keys or plaintext file contents. Managed key handling and server-side rendering are out of scope until Phase 7 and require explicit organization selection.

Authorization is not encryption, and encryption is not authorization. You need both. Encryption limits what a storage provider can learn from file contents; authorization decides who may obtain a ciphertext or a usable wrapped key. Revocation can stop future access checks and renewals, but cannot retract plaintext already viewed or exported.

Password-derived keys use Argon2id followed by HKDF with distinct labels for key wrapping and header authentication. A random per-file data encryption key (DEK) encrypts content; a key-encryption key (KEK) wraps the DEK. The server must never store passwords, recovery keys, unwrapped DEKs, or MAC keys.

Memory clearing is best effort. Dart lists can be overwritten when owned by the caller, but garbage collection, immutable strings, package internals, copies made by cryptographic APIs, operating system paging, and crash dumps prevent a reliable guarantee that every key copy is erased immediately. Plaintext temporary files must be app-private, excluded from backups, and cleaned when the viewer closes, the app backgrounds, and at next launch.

The Phase 1 core overwrites its owned password-byte, DEK, and plaintext chunk buffers after their last use where control flow permits. SecretKey instances and buffers allocated internally by `cryptography`, the isolate runtime, and the Dart VM are opaque and cannot be reliably zeroized by this package. This is a best-effort reduction of lifetime, not guaranteed erasure.

The core exposes an optional integrity observer interface so an app integration can bind an integrity failure to a private audit event and owner notification. The standalone CLI has no owner account or audit service, so it reports the generic failure locally. The observer receives no path, password, key, or plaintext from the core.

Use honest language: controlled viewing, copy-resistant, and blocks supported capture paths. Never promise that content cannot be copied or screenshotted.

## Format v2 vault key hierarchy (issue #12, 0.3.0)

The vault has one random 256-bit vault DEK. Per-file DEKs are wrapped under HKDF subkeys of the vault DEK; the vault DEK itself is wrapped by two independent (OR) wrappers — either one unlocks the vault. This is alternative unlock, **not** two-factor authentication, and the UI and docs say so wherever it is offered.

- Password wrapper: Argon2id → HKDF KEK wraps the vault DEK in `vault/vault.json` with AAD binding the format version and vault id. The password is never stored in any recoverable form. Changing the password re-wraps only the manifest (atomic swap; a crash leaves exactly one of the old/new passwords working).
- Biometric wrapper (optional, off by default): an Android Keystore AES-256-GCM key that requires a fresh biometric authentication for the decrypt operation itself (CryptoObject-bound, `BIOMETRIC_STRONG`, invalidated when biometric enrolment changes) wraps the same vault DEK. The wrapped blob is device-local: excluded from Android backup and from cloud backup, because its key cannot leave the device. Adding or removing a fingerprint invalidates the key; the blob is wiped, biometric unlock turns itself off, and the password opens the vault (re-enrolment is then possible).
- Threat delta, stated to the user before enrolment: any fingerprint or face enrolled on the phone can open the vault instead of the password. A weak device lock screen or shared enrolment therefore weakens the vault to that level; the password wrapper's Argon2id cost no longer gates an attacker who can present an enrolled biometric.
- Migration v1 → v2 runs on first password unlock: free-space pre-check, journal, per-container write-new → verify → swap, originals kept until each file commits, resumable after interruption, plaintext never written to disk. If migration cannot complete, the vault still unlocks and retries next time; biometric unlock is refused while migration is pending.
- Cloud backup includes the manifest (wrapped DEK only, no plaintext secret) with the v2 containers — a restored v2 vault without it could not be opened — and restore refuses v2 containers that arrive without a manifest. Share packages remain v1 password containers under their share credential.
