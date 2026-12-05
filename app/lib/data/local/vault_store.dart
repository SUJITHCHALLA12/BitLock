import 'dart:async';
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

/// Decrypted content of one vault entry, ready for a viewer.
///
/// Small entries arrive as bytes held in memory ([VaultViewBytes]);
/// entries above the store's view limit arrive as a temp file
/// ([VaultViewFile]) decrypted through the core's streaming path, so
/// viewing never has to hold the whole plaintext in memory.
sealed class VaultViewContent {
  /// Creates view content.
  const VaultViewContent();
}

/// View content held in memory. The bytes are caller-owned; clear
/// them when the viewer closes.
class VaultViewBytes extends VaultViewContent {
  /// Creates in-memory view content.
  const VaultViewBytes(this.bytes);

  /// The decrypted plaintext.
  final List<int> bytes;
}

/// View content in a temp file inside the vault's `view-tmp`
/// directory (app-private storage, random name).
///
/// The file is plaintext on disk for exactly the lifetime of the
/// viewing session: the caller must pass it to
/// [VaultStore.deleteViewFile] when the viewer closes. The store
/// also sweeps the whole directory on lock and the app sweeps it at
/// startup, so a crashed session cannot leave plaintext behind.
class VaultViewFile extends VaultViewContent {
  /// Creates temp-file view content.
  const VaultViewFile(this.file);

  /// The decrypted temp file.
  final File file;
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
/// - `vault/view-tmp/` — decrypted temp files for viewing entries
///   too large for memory; swept on lock, on startup, and from the
///   settings screen (see [VaultViewFile]).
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
  /// [viewBytesLimit] overrides [maxViewBytes] for the same reason:
  /// tests can exercise the temp-file viewing path without encrypting
  /// 64 MiB.
  VaultStore(this.root, {this.kdf = const KdfParams(), int? viewBytesLimit})
      : _viewBytesLimit = viewBytesLimit ?? maxViewBytes;

  /// Root directory that holds the vault (created on demand).
  final Directory root;

  /// KDF parameters used for containers this store creates.
  final KdfParams kdf;

  /// Largest plaintext, in bytes, that [readFileBytes] will decrypt
  /// into memory for the in-app viewers.
  static const int maxViewBytes = 64 * 1024 * 1024;

  /// The effective in-memory view limit for this store.
  final int _viewBytesLimit;

  String? _password;
  AuditLogStore? _audit;
  final Map<String, DateTime> _lastAccessed = <String, DateTime>{};
  final Set<String> _reportedCorrupt = <String>{};

  Directory get _vaultDir => Directory('${root.path}/vault');

  Directory get _filesDir => Directory('${_vaultDir.path}/files');

  Directory get _viewTmpDir => Directory('${_vaultDir.path}/view-tmp');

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

  /// Locks the vault: drops the in-memory password and cached state,
  /// and sweeps any viewing temp files (plaintext left on disk by a
  /// large-file viewing session must not outlive the unlock).
  void lock() {
    _password = null;
    _audit = null;
    _lastAccessed.clear();
    _reportedCorrupt.clear();
    unawaited(clearViewTempFiles());
  }

  /// Lists the vault's files by reading each container's encrypted
  /// metadata. Containers that fail authentication are skipped and
  /// recorded once per session in the audit log.
  Future<List<VaultEntry>> listEntries() async {
    final password = _requirePassword();
    _seedLastAccessedFromAudit();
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
  /// [VaultFileTooLargeException] when the plaintext exceeds the
  /// view limit, and [BitlockIntegrityException] when the container
  /// fails authentication. The returned bytes are caller-owned.
  Future<List<int>> readFileBytes(VaultEntry entry) async {
    final password = _requirePassword();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await readContainerInfo(file.path, password);
    if (info.plaintextLength > _viewBytesLimit) {
      throw VaultFileTooLargeException(info.plaintextLength);
    }
    final bytes = await decryptToBytes(file.path, password);
    await _recordView(entry.id);
    return bytes;
  }

  /// Opens [entry] for viewing, choosing the memory or temp-file
  /// path by size.
  ///
  /// Entries whose plaintext fits the view limit come back as
  /// [VaultViewBytes] (the `decryptToBytes` path; nothing touches
  /// disk). Larger entries are decrypted with the core's streaming
  /// [decryptFile] into a randomly named temp file in the vault's
  /// `view-tmp` directory and come back as [VaultViewFile]; the
  /// caller owns that file and must pass it to [deleteViewFile] when
  /// the viewer closes. Because `decryptFile` installs its output
  /// only after every chunk and end-of-file verify, a failed open
  /// leaves no plaintext behind. Throws [BitlockIntegrityException]
  /// when the container fails authentication.
  Future<VaultViewContent> openForViewing(VaultEntry entry) async {
    final password = _requirePassword();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await readContainerInfo(file.path, password);
    if (info.plaintextLength <= _viewBytesLimit) {
      final bytes = await decryptToBytes(file.path, password);
      await _recordView(entry.id);
      return VaultViewBytes(bytes);
    }
    await _viewTmpDir.create(recursive: true);
    final temp = File('${_viewTmpDir.path}/${_newId()}.tmp');
    await decryptFile(file.path, temp.path, password);
    await _recordView(entry.id);
    return VaultViewFile(temp);
  }

  /// Deletes a viewing temp file previously returned by
  /// [openForViewing]. Missing files are ignored.
  Future<void> deleteViewFile(File file) async {
    if (await file.exists()) {
      await file.delete();
    }
  }

  /// Deletes every file in the viewing temp directory and returns
  /// how many were removed. Used by the settings screen's
  /// clear-temporary-files action, by [lock], and by the app's
  /// startup sweep. Vault ciphertext is never touched: only the
  /// `view-tmp` directory is cleared.
  Future<int> clearViewTempFiles() async {
    var cleared = 0;
    if (await _viewTmpDir.exists()) {
      await for (final entity in _viewTmpDir.list()) {
        if (entity is File) {
          await entity.delete();
          cleared++;
        }
      }
    }
    return cleared;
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

  /// Renames [entry] to [newName] and returns the updated entry.
  ///
  /// The name lives only in the container's encrypted metadata, so
  /// this is the core's metadata rewrite ([renameContainer]): the
  /// data chunks and the file's key are untouched, the format is
  /// unchanged, and the rewritten container is re-authenticated
  /// before it is swapped into place. The swap goes through a
  /// backup name so an interrupted rename never leaves the entry
  /// duplicated or half-written; leftovers from an interrupted
  /// rename are reconciled at the start of the next rename of the
  /// same entry. Throws [ArgumentError] for an empty name or a name
  /// that would overflow the metadata record, and
  /// [BitlockIntegrityException] when the container fails
  /// authentication.
  Future<VaultEntry> renameEntry(VaultEntry entry, String newName) async {
    final password = _requirePassword();
    final trimmed = newName.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(newName, 'newName', 'Name must not be empty');
    }
    final source = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await readContainerInfo(source.path, password);
    final candidate = BitlockMetadata(
      filename: trimmed,
      mimeType: info.metadata.mimeType,
      createdAt: info.metadata.createdAt,
    );
    if (utf8.encode(jsonEncode(candidate.toJson())).length > 4096) {
      throw ArgumentError.value(
        newName,
        'newName',
        'Name is too long for the container metadata',
      );
    }
    final temp = File('${_filesDir.path}/${entry.id}.rename-tmp');
    final backup = File('${_filesDir.path}/${entry.id}.bitlock.bak');
    // Reconcile an interrupted earlier rename of this entry: a
    // leftover backup means the swap stopped midway — restore it if
    // the live container is missing, otherwise it is stale.
    if (await backup.exists()) {
      if (await source.exists()) {
        await backup.delete();
      } else {
        await backup.rename(source.path);
      }
    }
    if (await temp.exists()) {
      await temp.delete();
    }
    await renameContainer(
      source.path,
      temp.path,
      password,
      newFilename: trimmed,
    );
    try {
      // Re-authenticate the rewritten container before it becomes
      // the live one; a mismatch here means the rename did not take
      // and the original stays in place.
      final check = await readContainerInfo(temp.path, password);
      if (check.metadata.filename != trimmed) {
        throw StateError('Rename verification failed');
      }
    } on Object {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
    await source.rename(backup.path);
    try {
      await temp.rename(source.path);
    } on Object {
      await backup.rename(source.path);
      rethrow;
    }
    await backup.delete();
    await _audit?.append('File renamed', entry.id);
    return VaultEntry(
      id: entry.id,
      name: trimmed,
      kind: entry.kind,
      sizeBytes: await source.length(),
      addedAt: info.metadata.createdAt,
      lastAccessedAt: _lastAccessed[entry.id],
      mimeLabel: info.metadata.mimeType,
    );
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

  Future<void> _recordView(String entryId) async {
    _lastAccessed[entryId] = DateTime.now();
    await _audit?.append('File viewed', entryId);
  }

  /// Seeds the in-memory last-accessed map from the audit log.
  ///
  /// The log already records every view with a timestamp, so access
  /// times persist across restarts without any new on-disk metadata:
  /// the log stores entry IDs only (DECISIONS #11), and the newest
  /// `File viewed` event per entry wins. Values already recorded in
  /// this session are kept.
  void _seedLastAccessedFromAudit() {
    final audit = _audit;
    if (audit == null) {
      return;
    }
    for (final entry in audit.entries()) {
      if (entry.event == 'File viewed') {
        _lastAccessed.putIfAbsent(entry.detail, () => entry.at);
      }
    }
  }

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
