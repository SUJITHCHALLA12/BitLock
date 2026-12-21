import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../errors.dart';
import 'aead.dart';
import 'kdf.dart';
import 'keys.dart';

/// Format-v2 vault key hierarchy (issue #12, owner decision
/// 2026-12-18 after Claude + ChatGPT cross-checks).
///
/// A vault has one random 256-bit vault DEK. It is wrapped by two
/// independent (OR) wrappers — either one unlocks the vault; this
/// is alternative unlock, **not** two-factor authentication:
///
/// - the password wrapper in [VaultManifest]: Argon2id → HKDF KEK
///   wraps the DEK with AAD `ASCII("VAULT-DEK") || 0x02 || vaultId`;
/// - the biometric wrapper: an Android Keystore key that requires
///   a fresh biometric authentication for the decrypt operation
///   itself (CryptoObject-bound, invalidated by biometric
///   enrolment changes) wraps the same DEK. That blob is produced
///   and consumed only by the Android layer; the core never sees
///   the Keystore key, and the password is never stored in any
///   recoverable form.
///
/// Per-file DEKs are wrapped under subkeys HKDF-derived from the
/// vault DEK (see `vault_container_v2.dart`), so a password change
/// re-wraps only this manifest — no container is re-encrypted.

/// The persisted format-v2 vault manifest (`vault/vault.json`).
///
/// Holds no secret in plaintext: the vault DEK appears only wrapped
/// under the password-derived KEK. The biometric wrapped blob is
/// deliberately **not** part of the manifest — it lives in a
/// separate device-local file excluded from backup, because its
/// Keystore key cannot leave the device anyway.
class VaultManifest {
  /// Creates a manifest.
  const VaultManifest({
    required this.vaultId,
    required this.salt,
    required this.kdf,
    required this.wrappedDek,
  });

  /// Current manifest format version.
  static const int version = 2;

  /// Random 16-byte vault identifier, bound into every v2 AAD.
  final List<int> vaultId;

  /// Random 16-byte Argon2id salt for the password wrapper.
  final List<int> salt;

  /// Argon2id parameters for the password wrapper.
  final KdfParams kdf;

  /// Vault DEK wrapped under the password KEK:
  /// `nonce[12] || ciphertext[32] || tag[16]`.
  final List<int> wrappedDek;

  /// Serializes the manifest for storage.
  Map<String, Object> toJson() => <String, Object>{
        'version': version,
        'vaultId': base64Encode(vaultId),
        'salt': base64Encode(salt),
        'kdf': kdf.toJson(),
        'wrappedDek': base64Encode(wrappedDek),
      };

  /// Parses a stored manifest, rejecting anything malformed.
  ///
  /// A manifest that does not parse is treated exactly like a wrong
  /// password by callers: [BitlockIntegrityException], generic.
  factory VaultManifest.fromJson(Object? value) {
    try {
      if (value is! Map<String, dynamic> ||
          value.length != 5 ||
          value['version'] != version) {
        throw const FormatException('Invalid vault manifest');
      }
      final vaultId = base64Decode(value['vaultId'] as String);
      final salt = base64Decode(value['salt'] as String);
      final wrapped = base64Decode(value['wrappedDek'] as String);
      if (vaultId.length != 16 || salt.length != 16 || wrapped.length != 60) {
        throw const FormatException('Invalid vault manifest fields');
      }
      return VaultManifest(
        vaultId: vaultId,
        salt: salt,
        kdf: KdfParams.fromJson(value['kdf']),
        wrappedDek: wrapped,
      );
    } on BitlockIntegrityException {
      rethrow;
    } on Object {
      throw const BitlockIntegrityException(
        'Invalid password or BitLock data',
      );
    }
  }
}

List<int> _vaultDekAad(List<int> vaultId) =>
    <int>[...ascii.encode('VAULT-DEK'), VaultManifest.version, ...vaultId];

/// Creates a fresh vault DEK and its password wrapper.
///
/// Returns the manifest to persist and the DEK itself; ownership of
/// the DEK passes to the caller, who must clear it on lock.
Future<({VaultManifest manifest, List<int> dek})> createVaultManifest(
  String password, {
  KdfParams kdf = const KdfParams(),
}) async {
  final vaultId = secureRandomBytes(16);
  final salt = secureRandomBytes(16);
  final dek = secureRandomBytes(32);
  try {
    final keys = await deriveKeys(password, salt, kdf);
    final wrapped = await encryptAead(
      dek,
      keys.kek,
      secureRandomBytes(12),
      aad: _vaultDekAad(vaultId),
    );
    return (
      manifest: VaultManifest(
        vaultId: vaultId,
        salt: salt,
        kdf: kdf,
        wrappedDek: wrapped,
      ),
      dek: dek,
    );
  } on Object {
    dek.fillRange(0, dek.length, 0);
    rethrow;
  }
}

/// Unwraps the vault DEK with [password].
///
/// Throws [BitlockIntegrityException] for a wrong password or a
/// tampered manifest — the two are indistinguishable by design.
/// Ownership of the returned DEK passes to the caller.
Future<List<int>> unwrapVaultDek(VaultManifest manifest, String password) async {
  final keys = await deriveKeys(password, manifest.salt, manifest.kdf);
  try {
    final dek = await decryptAead(
      manifest.wrappedDek,
      keys.kek,
      aad: _vaultDekAad(manifest.vaultId),
    );
    if (dek.length != 32) {
      throw const FormatException('Invalid vault DEK');
    }
    return dek;
  } on Object {
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
}

/// Re-wraps the same vault DEK under a new password (fresh salt).
///
/// This is the whole of a format-v2 password change: containers,
/// the biometric wrapper, and the vault id are untouched. The
/// caller is responsible for installing the returned manifest
/// atomically (write temp, swap, verify, then drop the old one).
Future<VaultManifest> rewrapVaultManifest(
  VaultManifest manifest,
  List<int> dek,
  String newPassword, {
  KdfParams? kdf,
}) async {
  if (dek.length != 32) {
    throw ArgumentError.value(dek.length, 'dek.length');
  }
  final params = kdf ?? manifest.kdf;
  final salt = secureRandomBytes(16);
  final keys = await deriveKeys(newPassword, salt, params);
  final wrapped = await encryptAead(
    dek,
    keys.kek,
    secureRandomBytes(12),
    aad: _vaultDekAad(manifest.vaultId),
  );
  return VaultManifest(
    vaultId: manifest.vaultId,
    salt: salt,
    kdf: params,
    wrappedDek: wrapped,
  );
}

/// Derives the per-file wrapping KEK and header-MAC key from the
/// vault DEK via HKDF-SHA256 with v2 info labels, mirroring the
/// password path's `deriveKeys` separation.
Future<DerivedKeys> deriveVaultSubkeys(List<int> vaultDek) async {
  if (vaultDek.length != 32) {
    throw ArgumentError.value(vaultDek.length, 'vaultDek.length');
  }
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final root = SecretKey(vaultDek);
  final kek = await hkdf.deriveKey(
    secretKey: root,
    info: utf8.encode('bitlock/v2/file-kek'),
  );
  final mac = await hkdf.deriveKey(
    secretKey: root,
    info: utf8.encode('bitlock/v2/header-mac'),
  );
  return DerivedKeys(kek: kek, headerMacKey: mac);
}
