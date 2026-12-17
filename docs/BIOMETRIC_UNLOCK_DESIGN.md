# Biometric unlock — design proposal (issue #12)

Status: **proposed, pending owner decision.** Nothing in this document
is implemented. The settings toggle (`biometricUnlock`, off by
default) and the optional `onBiometricUnlock` callback on
`UnlockVaultScreen` are UI scaffolding only; no biometric prompt can
release a key today, and this proposal exists so the key-release
design is decided and recorded before any crypto code ships.

## The fact that shapes the design

BitLock has **no single vault key**. Each container (the verifier and
every stored file) carries its own salt; the password is held in
memory while unlocked and every file operation re-derives keys from
it with Argon2id → HKDF → KEK → per-file DEK (`VaultStore`,
`docs/SECURITY_MODEL.md`). A fingerprint cannot derive any of that.

So "biometric unlock" can only mean one of:

| Option | What is stored | Verdict |
|---|---|---|
| A. Keystore-wrapped password | The vault password, encrypted under an Android Keystore key that requires biometric authentication for every use | Workable now, no format change. Needs the owner to accept the threat delta below. |
| B. Vault master key refactor | A random vault key wrapped by both the password and a biometric Keystore key; containers re-wrapped under it | Cleaner long-term, but it is a container-format v2 migration touching every file operation. Not a toggle-sized change. |
| C. `local_auth` + `flutter_secure_storage` | Password in secure storage, read after a biometric prompt succeeds | **Rejected.** The prompt and the read are not cryptographically bound: anything that can run code as the app (or read its storage on a rooted device) gets the password without a finger. That is a weaker path than the password alone, which issue #12 forbids. |

Recommendation: **A, only with explicit owner sign-off** on the
threat delta, or defer to B. Do not ship C.

## Threat delta of option A (read before approving)

- Any biometric enrolled on the device becomes a vault credential.
  A second person's enrolled finger opens the vault.
- The stored secret is the **password itself**, not a scoped key. If
  it is ever extracted (rooted/compromised device, Keystore flaw),
  it also opens cloud backups and any other place the user reused
  that password. A wrapped DEK would not have that blast radius.
- Coercion and sleeping-owner attacks get easier: a finger is harder
  to withhold than a password.
- Unlock still runs Argon2id (~5 s on entry-level hardware, decision
  #4). Biometrics save typing, not waiting.
- What does **not** change: password unlock stays authoritative and
  always available; disabling biometrics deletes the wrapped copy
  and the Keystore key, leaving no weaker path; the server still
  never sees a password or key.

## Proposed implementation (option A)

Platform channel, no new Dart dependency. `local_auth` alone cannot
bind a CryptoObject to a Keystore key, so the prompt must be driven
from Kotlin either way; adding the plugin would only add surface.

1. **Android plumbing**
   - Add `androidx.biometric:biometric` (record it in
     `docs/DEPENDENCIES.md` with license/version per AGENTS.md).
   - `MainActivity` extends `FlutterFragmentActivity`.
   - Manifest: `USE_BIOMETRIC` permission.
   - New `bitlock/biometric` method channel next to the existing
     `bitlock/security`, `bitlock/deep_links`, and
     `bitlock/incoming_files` channels.
2. **Keystore key**
   - AES-256-GCM key in AndroidKeyStore, alias e.g.
     `bitlock_biometric_wrap_v1`.
   - `setUserAuthenticationRequired(true)` with per-use
     authentication (no validity window): every decrypt needs a
     fresh `BiometricPrompt` with a `CryptoObject`.
   - `setInvalidatedByBiometricEnrollment(true)`: enrolling a new
     finger/face permanently invalidates the key; the app detects
     `KeyPermanentlyInvalidatedException`, wipes the wrapped copy,
     turns the toggle off, and falls back to the password.
   - Prefer StrongBox where available, fall back to TEE; never fall
     back to a software key silently — record which was used in the
     audit log (no secret material).
   - `BIOMETRIC_STRONG` only; no device-credential (PIN/pattern)
     fallback inside the prompt — the vault password is the
     fallback, and mixing the two blurs which secret protects what.
3. **Enrolment (turning the toggle on)**
   - Only from an unlocked session, after re-entering the vault
     password and an explicit confirmation that names the threat
     delta in plain language.
   - Encrypt the password with the Keystore key (this first encrypt
     also requires a biometric prompt, proving enrolment works).
   - Store only ciphertext + IV in app-private storage
     (`allowBackup="false"` already set). Never store the password,
     a hash of it, or the key outside the Keystore.
4. **Unlock**
   - Button shown only when the toggle is on, a wrapped copy
     exists, and biometrics are enrolled.
   - Prompt → `CryptoObject` decrypt → hand the password to the
     existing `VaultStore.unlock` path unchanged. Any failure,
     cancel, lockout, or invalidation falls back to the password
     field with the same generic error language as today; the
     underlying exception is never shown.
   - **After reboot, password first**: record `Settings.Global.BOOT_COUNT`
     at enrolment/last password unlock; a changed boot count forces
     one password unlock before biometrics are offered again.
5. **Turning off / password change / vault reset**
   - Delete the Keystore key and the wrapped copy, verify deletion,
     then flip the toggle. Password change re-enrols or disables —
     never leave a wrapped copy of a stale password.
6. **Audit**: log enrol, biometric unlock success/failure, disable,
   and invalidation events with no secret material, matching the
   existing audit-log rules.

## Tests required before merge

- Unit/widget: toggle off ⇒ no button, no channel call; cancel and
  failure fall back to password; invalidation wipes state and
  disables the toggle; boot-count change forces password; disable
  deletes key + ciphertext (fake channel).
- Negative: tampered ciphertext/IV fails closed with the generic
  error; wrong-password enrolment is refused.
- On-device (owner): fingerprint enrolled → unlock works; finger
  removed / new finger enrolled → key invalidated, password fallback
  works; reboot → password required first; lockout after repeated
  failures → password path unaffected. This is the last checkbox on
  issue #12 and cannot be closed from CI.

## Decision needed from the owner

1. Accept option A's threat delta (stored secret is the password;
   any enrolled biometric opens the vault), defer to the master-key
   refactor (B), or drop biometric unlock?
2. If A: StrongBox-required (excludes some devices) or
   StrongBox-preferred with TEE fallback?
3. If A: keep the after-reboot password requirement, or allow
   biometrics immediately after reboot?

On approval, record the choice as the next `docs/DECISIONS.md` entry
and update `docs/SECURITY_MODEL.md` / `docs/THREAT_MODEL.md` in the
same PR as the implementation.
