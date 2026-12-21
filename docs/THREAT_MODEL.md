# Threat model

This document describes intended protections. The Phase 0 repository does not yet implement the future app and cloud controls; each phase must update the model when it adds an attack surface.

## BitLock protects against

- stolen encrypted files
- unauthorized account access
- expired and revoked credentials
- modified ciphertext
- casual extraction
- unauthorized downloads
- normal copy/screenshot paths
- stolen share links after revocation
- database ciphertext exposure

## BitLock cannot guarantee protection against

- camera photographing the screen
- malware on a trusted device
- root-level compromise
- memory inspection after authorized decryption
- a user retyping visible content
- a user deliberately sharing plaintext
- screenshots outside supported platform capabilities
- already-exported plaintext

These are product goals, not claims that all controls exist today. Platform support and threat coverage must be verified before describing a control as active.

## Phase 1 attack surface and mitigations

The cryptographic core adds password guessing against stolen containers, malformed headers intended to consume resources, nonce/key misuse, container tampering, and plaintext temporary-file exposure. Argon2id raises password-guessing cost but cannot rescue a weak password; resource parameters are bounded before derivation; fresh CSPRNG values and per-file DEKs separate files; header and per-record authentication fail closed; decrypted output remains in a `.part` file until all records and EOF validate. App-private viewer lifecycle controls and platform capture controls are not implemented until Phase 2 and Phase 5.

## Format v2 / biometric unlock attack surface (issue #12, 0.3.0)

- Enrolled-biometric attacker: anyone whose fingerprint/face is enrolled on the phone can unlock instead of the password (OR wrappers, not 2FA). Mitigations: off by default, explicit threat-delta confirmation at enrolment, `BIOMETRIC_STRONG` only, CryptoObject-bound Keystore operation (no boolean "authenticated" flag to flip), key invalidated by enrolment changes with password fallback.
- Wrapped-blob theft: the biometric blob is useless off-device (Keystore key is non-exportable, StrongBox preferred with TEE fallback) and is excluded from Android and cloud backup. The manifest's password wrapper is only as strong as the password under Argon2id, exactly as v1 containers were.
- Downgrade/transplant: version byte and vault id are bound into header, metadata, chunk, and wrapper AADs; a v2 container relabelled v1, moved to another vault, or paired with another vault's manifest fails authentication.
- Migration interruption: journal + write-new/verify/swap per container; originals survive until each commit; a torn migration resumes or leaves a readable mixed vault, never a half-encrypted one. Free-space pre-check defers migration rather than failing unlock.
- Not covered: a rooted/malware-compromised device, coercion, or an attacker who can present the owner's live biometric — unchanged from the limits above.
