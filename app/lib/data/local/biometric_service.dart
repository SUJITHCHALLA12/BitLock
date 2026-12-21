import 'package:flutter/services.dart';

/// The Keystore biometric key was permanently invalidated —
/// typically because a fingerprint/face was added or removed.
/// The stored blob can never be decrypted again; the caller must
/// delete it, turn biometric unlock off, and fall back to the
/// vault password (which always still works).
class BiometricInvalidatedException implements Exception {
  /// Creates the exception.
  const BiometricInvalidatedException();

  @override
  String toString() => 'BiometricInvalidatedException';
}

/// Dart side of the `bitlock/biometric` platform channel.
///
/// The Android layer owns the Keystore key: AES-256-GCM,
/// `setUserAuthenticationRequired(true)` with per-use
/// authentication, `setInvalidatedByBiometricEnrollment(true)`,
/// StrongBox preferred with TEE fallback, `BIOMETRIC_STRONG`
/// only. Enrolment and unlock both run a `BiometricPrompt` with a
/// `CryptoObject`, so the biometric check authorises the actual
/// encrypt/decrypt operation — it is not a boolean gate in front
/// of a readable secret. What crosses the channel is the vault
/// DEK (enrolment, from the unlocked session; unlock, back into
/// it) and the opaque wrapped blob. The vault password never
/// crosses and is never stored.
class BiometricService {
  /// Creates the service. [channel] is injectable for tests.
  const BiometricService({
    MethodChannel channel = const MethodChannel('bitlock/biometric'),
  }) : _channel = channel;

  final MethodChannel _channel;

  /// Whether strong biometrics are enrolled and usable, and the
  /// device supports an authentication-bound Keystore key.
  Future<bool> isAvailable() async {
    try {
      return await _channel.invokeMethod<bool>('isAvailable') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Wraps [vaultDek] under a fresh biometric Keystore key after
  /// a successful prompt, bound to [vaultId] as AAD. Returns the
  /// opaque blob to persist, or null when the user cancelled or
  /// biometrics are unavailable.
  Future<List<int>?> enroll(List<int> vaultDek, List<int> vaultId) async {
    try {
      final blob = await _channel.invokeMethod<Uint8List>(
        'enroll',
        <String, Object>{
          'dek': Uint8List.fromList(vaultDek),
          'vaultId': Uint8List.fromList(vaultId),
        },
      );
      return blob?.toList();
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Unwraps [blob] after a successful biometric prompt and
  /// returns the vault DEK. Returns null on cancel/failure.
  /// Throws [BiometricInvalidatedException] when the Keystore
  /// key was invalidated by an enrolment change.
  Future<List<int>?> unlock(List<int> blob, List<int> vaultId) async {
    try {
      final dek = await _channel.invokeMethod<Uint8List>(
        'unlock',
        <String, Object>{
          'blob': Uint8List.fromList(blob),
          'vaultId': Uint8List.fromList(vaultId),
        },
      );
      return dek?.toList();
    } on PlatformException catch (e) {
      if (e.code == 'invalidated') {
        throw const BiometricInvalidatedException();
      }
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Deletes the Keystore key. The caller deletes the blob.
  Future<void> disable() async {
    try {
      await _channel.invokeMethod<void>('disable');
    } on PlatformException {
      // Best effort: a leftover key without its blob wraps
      // nothing reachable.
    } on MissingPluginException {
      // No Android layer (tests/preview): nothing to delete.
    }
  }

  /// Available storage bytes on the vault's volume (Android
  /// StatFs), for the migration free-space pre-check. Null when
  /// unknown.
  Future<int?> freeSpaceBytes() async {
    try {
      return await _channel.invokeMethod<int>('freeSpace');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
