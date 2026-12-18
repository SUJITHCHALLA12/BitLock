# `.bitlock` container format

All integers are unsigned big-endian unless stated otherwise.

## Version 1 (legacy vault containers, share packages)

Share packages remain version 1 (password-credential containers);
vault containers migrate to version 2 on first unlock after the
0.3.0 upgrade and are never written as v1 again once a vault DEK
exists.

| Field | Size | Meaning |
|---|---:|---|
| Magic | 4 bytes | ASCII `BLK1` |
| Version | 1 byte | `0x01` |
| JSON length | 4 bytes | UTF-8 JSON byte count, from 1 through 16 KiB |
| Header JSON | JSON length | UTF-8 object with the exact keys below |
| Header MAC | 16 bytes | First 16 bytes of HMAC-SHA256 over magic, version, length, and JSON |

Header JSON keys: `id` is base64 of a random 16-byte file ID; `s` is base64 of a random 16-byte Argon2id salt; `w` is base64 of the 60-byte wrapped DEK (`nonce[12] || ciphertext[32] || tag[16]`); `cs` is the chunk plaintext size (1 byte through 16 MiB); `pl` is the original file length; `kdf` is `{ "m": memoryKiB, "t": iterations, "p": parallelism }`. To bound unauthenticated resource use, accepted KDF parameters are 8 to 262,144 KiB memory (and at least `8*p` KiB), 1 to 10 iterations, and 1 to 16 parallelism. Original filename, MIME type, and creation time must not be put in plaintext header fields.

The Argon2id output is 32 bytes (default memory 65,536 KiB, 3 iterations, 2 lanes). HKDF-SHA256 derives separate 32-byte KEK and header-MAC keys using info labels `bitlock/kek` and `bitlock/header-mac`. AES-256-GCM wraps a fresh random 32-byte DEK under the KEK with AAD `ASCII("DEK") || fileId`. Verify the header MAC before DEK unwrapping or chunk processing.

The header is followed by one encrypted metadata record, then the file data chunks. Each record is `nonce[12] || ciphertext || tag[16]`. The metadata plaintext is UTF-8 JSON containing `filename`, `mimeType`, and `createdAt` (UTC ISO-8601); its plaintext is capped at 4 KiB, and its AAD is `ASCII("META") || fileId || headerMAC`. The metadata ciphertext length is inferred from the file length minus the header and expected data chunk lengths. No trailing bytes are allowed.

Data chunks use AES-256-GCM with a fresh random 12-byte nonce. Chunk AAD is `ASCII("CHUNK") || fileId || uint32(index) || byte(isLast) || headerMAC`. A zero-length file has exactly one empty data chunk. Otherwise count is `ceil(pl / cs)`, every non-final data chunk is `cs` bytes, and the final data chunk has the remainder (or `cs` when evenly divisible). A valid container has no bytes after its final data chunk.

## Version 2 (vault containers, issue #12)

A vault has one random 256-bit **vault DEK**, wrapped by two
independent wrappers — either one unlocks the vault. These are
alternative unlock paths, **not** two-factor authentication:

- **Password wrapper** in `vault/vault.json` (the manifest):
  `{version: 2, vaultId, salt, kdf, wrappedDek}` (base64 fields).
  Argon2id(password, salt, kdf) → HKDF KEK (info `bitlock/kek`)
  AES-256-GCM-wraps the vault DEK with AAD
  `ASCII("VAULT-DEK") || 0x02 || vaultId`. The password is never
  stored in any recoverable form.
- **Biometric wrapper** in `vault/biometric.wrap` (device-local,
  excluded from Android backup and cloud backup): the vault DEK
  wrapped by an Android Keystore AES-256-GCM key requiring a
  fresh `BIOMETRIC_STRONG` authentication for the decrypt
  operation itself (`BiometricPrompt` + `CryptoObject`,
  `setUserAuthenticationRequired(true)`, per-use,
  `setInvalidatedByBiometricEnrollment(true)`, StrongBox
  preferred with TEE fallback). Blob is
  `iv[12] || ciphertext || tag[16]`, AAD
  `ASCII("VAULT-DEK-BIO") || 0x02 || vaultId`.

A password change re-wraps only the manifest (fresh salt,
atomic swap); containers and the biometric wrapper are
untouched. A biometric enrolment change invalidates the
Keystore key; the blob is deleted and the password path —
always available — re-enrols it.

### V2 container header

Same framing as v1 with version byte `0x02`. Header JSON keys:
`id` file ID (16 bytes), `vlt` vault ID (16 bytes), `w` wrapped
per-file DEK (60 bytes), `cs`, `pl` as v1, and `cm` the 16-byte
chunk-AAD MAC (below). No salt/KDF fields: per-file DEKs are
wrapped under HKDF subkeys of the vault DEK (info labels
`bitlock/v2/file-kek` and `bitlock/v2/header-mac`). The header
MAC covers magic, version, length, and JSON exactly as v1, so
the version byte and vault ID cannot be rewritten without
failing authentication (no silent downgrade to v1, no transplant
into another vault).

AAD bindings:

- DEK wrap: `ASCII("DEK2") || vaultId || fileId`
- Metadata record: `ASCII("META2") || vaultId || fileId || headerMAC`
- Data chunks: `ASCII("CHUNK") || fileId || uint32(index) ||
  byte(isLast) || cm` — the exact v1 chunk AAD, where `cm` is
  the v1 header MAC for a migrated container and a fresh random
  value (authenticated by the v2 header MAC) for a new one.

Keeping the chunk AAD stable lets migration rewrite only the
header and metadata record and copy chunk bytes verbatim after
authenticating every chunk in memory; plaintext never reaches
disk during migration.

### V1 → V2 migration

On the first password unlock of a v1 vault: free-space
pre-check (vault size + headroom, when the platform can
answer), journal (`vault/migration.json`) written, manifest
written atomically, then each container (verifier first) is
migrated to a temp file, fully authenticated, verified as v2,
swapped into place with the v1 original kept until that file's
swap commits, and journalled. The journal is removed only when
every container is v2. Interruption at any point resumes on
the next password unlock (biometric unlock is refused while a
journal exists); a vault that cannot migrate yet (for example,
not enough free space, or a container that fails
authentication) still unlocks as v1 for that session and
retries next time. Migration is idempotent: v2 containers are
skipped, interrupted swaps are reconciled from their
backup/temp pair.
