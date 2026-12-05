import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bitlock_core/bitlock_core.dart';

import '../../features/audit/audit_log_screen.dart';
import '../../features/vault/vault_entry.dart';
import 'audit_log_store.dart';

/// Thrown when a vault file is too large to decrypt into memory for the
/// in-app viewers.
class VaultFileTooLargeException implements Exception {
  /// Creates the exception for a plaintext of [plaintextLength] bytes.
  const VaultFileTooLargeException(this.plaintextLength);

  /// Size of the plaintext that was refused, in bytes.
  final int plaintextLength;

  @override
  String toString() =>
      'VaultFileTooLargeException: $plaintextLength bytes exceeds the '
      'in-memory viewing limit';
}

/// The real local vault: a directory of version 1 BitLock containers
/// managed through `bitlock_core`.
///
/// Layout under [root]:
/// - `vault/vault.bitlock` — a small verifier container. Creating a
///   vault writes it; unlocking means reading its authenticated
///   metadata with the supplied password, which succeeds only for the
///   correct password.
/// - `vault/files/<id>.bitlock` — one container per stored file. The
///   `<id>` is random; the file's name, MIME type, and creation time
///   live only inside the container's encrypted metadata (the core's
///   metadata-privacy contract), so nothing about a file is readable
///   from disk before unlock.
/// - `vault/audit.log` — the append-only audit log (see
///   [AuditLogStore]); its details are entry IDs, not file names.
///
/// The password is held in memory only while the vault is unlocked and
/// is dropped by [lock]. Dart strings cannot be zeroed, so clearing is
/// best-effort, the same standard the core documents for its buffers.
///
/// Note on cost: every container carries its own salt, so each file
/// operation runs one Argon2id derivation with the production
/// parameters (~5 s on entry-level hardware, per the Phase 1
/// benchmark). Listing a vault therefore costs one derivation per file.
class VaultStore {
  /// Creates a store rooted at [root]. [kdf] overrides the parameters
  /// used when *creating* containers (decryption always uses the
  /// parameters stored in each container's header); it exists so tests
  /// can use fast parameters and defaults to production strength.
  VaultStore(this.root, {this.kdf = const KdfParams()});

  /// Root directory that holds the vault (created on demand).
  final Directory root;

  /// KDF parameters used for containers this store creates.
  final KdfParams kdf;

  /// Largest plaintext, in bytes, that [readFileBytes] will decrypt
  /// into memory for the in-app viewers.
  static const int maxViewBytes = 64 * 1024 * 1024;

  String? _password;
  AuditLogStore? _audit;
  final Map<String, DateTime> _lastAccessed = <String, DateTime>{};
  final Set<String> _reportedCorrupt = <String>{};

  Directory get _vaultDir => Directory('${root.path}/vault');

  Directory get _filesDir => Directory('${_vaultDir.path}/files');

  File get _verifierFile => File('${_vaultDir.path}/vault.bitlock');

  /// Whether the vault is currently unlocked in this session.
  bool get isUnlocked => _password != null;

  /// Whether a vault already exists under [root].
  Future<bool> hasVault() => _verifierFile.exists();

  /// Creates a new vault protected by [password]. Returns false when a
  /// vault already exists or the verifier container cannot be written.
  Future<bool> createVault(String password) async {
    if (await hasVault()) {
      return false;
    }
    await _filesDir.create(recursive: true);
    final seed = File('${_vaultDir.path}/.seed');
    try {
      await seed.writeAsBytes(utf8.encode('bitlock-vault-v1'), flush: true);
      await encryptFile(
        seed.path,
        _verifierFile.path,
        password,
        kdf: kdf,
        filename: 'vault.bitlock',
        mimeType: 'application/x-bitlock-vault',
      );
    } on Object {
      return false;
    } finally {
      if (await seed.exists()) {
        await seed.delete();
      }
    }
    _password = password;
    _audit = await _openAudit();
    await _audit!.append('Vault created', '');
    return true;
  }

  /// Unlocks the vault with [password]. Returns false for a wrong
  /// password or when no vault exists; the failure is generic, exactly
  /// as the core reports it.
  Future<bool> unlock(String password) async {
    if (!await hasVault()) {
      return false;
    }
    try {
      await readContainerInfo(_verifierFile.path, password);
    } on BitlockIntegrityException {
      return false;
    }
    _password = password;
    _audit = await _openAudit();
    await _audit!.append('Vault opened', '');
    return true;
  }

  /// Locks the vault: drops the in-memory password and cached state.
  void lock() {
    _password = null;
    _audit = null;
    _lastAccessed.clear();
    _reportedCorrupt.clear();
  }

  /// Lists the vault's files by reading each container's encrypted
  /// metadata. Containers that fail authentication are skipped and
  /// recorded once per session in the audit log.
  Future<List<VaultEntry>> listEntries() async {
    final password = _requirePassword();
    final entries = <VaultEntry>[];
    if (await _filesDir.exists()) {
      await for (final entity in _filesDir.list()) {
        if (entity is! File || !entity.path.endsWith('.bitlock')) {
          continue;
        }
        final id = entity.uri.pathSegments.last.replaceAll('.bitlock', '');
        try {
          final info = await readContainerInfo(entity.path, password);
          entries.add(
            VaultEntry(
              id: id,
              name: info.metadata.filename,
              kind: _kindForMime(info.metadata.mimeType),
              sizeBytes: await entity.length(),
              addedAt: info.metadata.createdAt,
              lastAccessedAt: _lastAccessed[id],
              mimeLabel: info.metadata.mimeType,
            ),
          );
        } on BitlockIntegrityException {
          if (_reportedCorrupt.add(id)) {
            await _audit?.append('File failed its integrity check', id);
          }
        }
      }
    }
    entries.sort((a, b) => b.addedAt.compareTo(a.addedAt));
    return entries;
  }

  /// Encrypts the file at [sourcePath] into the vault under its
  /// original [filename] and returns the new entry.
  Future<VaultEntry> importFile({
    required String sourcePath,
    required String filename,
  }) async {
    final password = _requirePassword();
    await _filesDir.create(recursive: true);
    final id = _newId();
    final dest = File('${_filesDir.path}/$id.bitlock');
    await encryptFile(
      sourcePath,
      dest.path,
      password,
      kdf: kdf,
      filename: filename,
    );
    final info = await readContainerInfo(dest.path, password);
    await _audit?.append('File added', id);
    return VaultEntry(
      id: id,
      name: info.metadata.filename,
      kind: _kindForMime(info.metadata.mimeType),
      sizeBytes: await dest.length(),
      addedAt: info.metadata.createdAt,
      mimeLabel: info.metadata.mimeType,
    );
  }

  /// Fully decrypts [entry] into memory for viewing. Throws
  /// [VaultFileTooLargeException] when the plaintext exceeds
  /// [maxViewBytes], and [BitlockIntegrityException] when the container
  /// fails authentication. The returned bytes are caller-owned.
  Future<List<int>> readFileBytes(VaultEntry entry) async {
    final password = _requirePassword();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await readContainerInfo(file.path, password);
    if (info.plaintextLength > maxViewBytes) {
      throw VaultFileTooLargeException(info.plaintextLength);
    }
    final bytes = await decryptToBytes(file.path, password);
    _lastAccessed[entry.id] = DateTime.now();
    await _audit?.append('File viewed', entry.id);
    return bytes;
  }

  /// Decrypts [entry] to [destPath] (which must not already exist, per
  /// the core's overwrite-refusal contract) and records the export.
  Future<void> exportFile(VaultEntry entry, String destPath) async {
    final password = _requirePassword();
    await decryptFile(
      '${_filesDir.path}/${entry.id}.bitlock',
      destPath,
      password,
    );
    await _audit?.append('File exported', entry.id);
  }

  /// Deletes [entry]'s container. This is the user deleting their own
  /// file from the vault home, never a response to tampering.
  Future<void> deleteEntry(VaultEntry entry) async {
    _requirePassword();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    if (await file.exists()) {
      await file.delete();
    }
    _lastAccessed.remove(entry.id);
    await _audit?.append('File deleted', entry.id);
  }

  /// Audit entries for display, newest first. Entry-ID details are
  /// resolved to file names using [names] (entry ID → name, as built
  /// from [listEntries]); unknown IDs are shown as a generic label so
  /// the log never invents a name.
  Future<List<AuditLogEntry>> auditEntries({
    Map<String, String> names = const <String, String>{},
  }) async {
    final audit = _audit;
    if (audit == null) {
      return const <AuditLogEntry>[];
    }
    return audit
        .entries()
        .map(
          (entry) => AuditLogEntry(
            at: entry.at,
            event: entry.event,
            detail: entry.detail.isEmpty
                ? entry.detail
                : names[entry.detail] ?? 'A vault file',
          ),
        )
        .toList(growable: false);
  }

  /// Whether the on-disk audit log's hash chain verifies.
  Future<bool> auditChainValid() async =>
      _audit != null && await _audit!.verifyChain();

  Future<AuditLogStore> _openAudit() async {
    final store = AuditLogStore(File('${_vaultDir.path}/audit.log'));
    await store.load();
    return store;
  }

  String _requirePassword() {
    final password = _password;
    if (password == null) {
      throw StateError('Vault is locked');
    }
    return password;
  }

  static String _newId() {
    final rng = Random.secure();
    return List<int>.generate(
      16,
      (_) => rng.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static VaultEntryKind _kindForMime(String mimeType) {
    if (mimeType == 'application/pdf') {
      return VaultEntryKind.pdf;
    }
    if (mimeType.startsWith('image/')) {
      return VaultEntryKind.image;
    }
    if (mimeType == 'text/plain') {
      return VaultEntryKind.text;
    }
    return VaultEntryKind.other;
  }
}
