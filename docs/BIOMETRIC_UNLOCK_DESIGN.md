# Biometric unlock — format-v2 vault DEK (issue #12)

Status: **implemented** (0.3.0). Owner decision 2026-12-18,
after Claude and ChatGPT cross-checked the design separately
and both recommended the same option: **format v2 with a random
vault DEK** (the former "Option B"), not a Keystore-wrapped
password (Option A) and not `local_auth` + secure storage
(Option C, still rejected: the prompt would not be
cryptographically bound to key release).

## Design as implemented

- One random 256-bit vault DEK per vault. Per-file DEKs are
  wrapped under HKDF subkeys of it; container format v2 is
  specified in `docs/FORMAT.md`.
- Two **independent (OR)** wrappers unlock the vault DEK —
  alternative unlock, **not two-factor authentication**:
  - password: Argon2id → HKDF KEK, wrapper in
    `vault/vault.json`, AAD binds version + vault ID;
  - biometric: Android Keystore AES-256-GCM key,
    `setUserAuthenticationRequired(true)`, per-use,
    `setInvalidatedByBiometricEnrollment(true)`, StrongBox
    preferred with TEE fallback, `BIOMETRIC_STRONG` only, no
    device-credential fallback in the prompt. Enrolment and
    unlock both use `BiometricPrompt` with a `CryptoObject`, so
    the biometric authorises the encrypt/decrypt operation
    itself. The blob lives in `vault/biometric.wrap`, excluded
    from Android backup (`allowBackup=false` plus backup /
    data-extraction rules) and never uploaded by cloud backup.
- The password is never stored in any recoverable form. A
  biometric bypass yields at most this vault's DEK on this
  device — not a reusable password.
- Password change = manifest re-wrap only (fresh salt, atomic
  swap with aside-copy recovery; exactly one password works
  after a crash at any point).
- Biometric enrolment change → Keystore key permanently
  invalidated → blob deleted, toggle off, password fallback,
  re-enrol from Settings. The password path always works.
- V1 vaults migrate on first password unlock: journal,
  free-space pre-check, per-container temp-write → full
  authentication → verify → swap (v1 original kept until that
  file commits), idempotent resume. A vault that cannot
  migrate yet still unlocks as v1; the upgrade never locks the
  owner out. Biometric unlock is refused while migration is
  pending.
- Settings toggle flips only after enrolment/disable really
  happened, and turning it on first names the threat delta:
  any enrolled biometric opens the vault, instead of the
  password, not in addition to it. Coercion/sleeping-owner and
  second-person-enrolled-finger risks are inherent to OR
  wrappers and are stated in that dialog.
- Cloud backup includes the manifest (without it a restored v2
  vault could not be opened) and refuses to restore v2
  containers without one. The biometric blob is never backed
  up; biometric unlock must be re-enrolled after a restore.
- Share packages remain v1 password-credential containers,
  unchanged.

## Tests

Core (`vault_format_v2_test.dart`): manifest round-trip, wrong
password / tampered / transplanted wrapper fail closed,
password re-wrap, v2 round-trip (incl. empty), wrong DEK /
wrong vault / downgrade byte / header and chunk tampering fail
closed, v2 rename, container migration preserves plaintext and
metadata, wrong-password and chunk-tampered migration write
nothing.

App (`vault_format_v2_test.dart`): legacy vault migrates on
unlock with every file intact, idempotent repeated unlocks,
interrupted migration resumes (journal/manifest crash points),
mid-swap crash recovers the verified temp, free-space deferral
still unlocks and migrates later, password change, crash
during password change leaves exactly one password working
(all three crash points), DEK unlock verifies against the
verifier, biometric invalidation surfaces as a typed exception
(fake channel), cancel returns null.

## Still device-only (owner, before closing #12)

CI cannot prove the Android half. On a real phone:
fingerprint enrolled → enrol in Settings → lock → biometric
unlock works; add/remove a fingerprint → key invalidated,
password fallback works, re-enrol works; cancel/lockout →
password path unaffected; reboot → biometric unlock behaviour;
StrongBox vs TEE path on the owner's device; v1 vault from the
0.2.4 build migrates in place with files intact.
