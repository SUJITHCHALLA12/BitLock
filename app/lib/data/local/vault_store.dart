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

/// The real local vault, format v2 (issue #12).
///
/// Layout under [root]:
/// - `vault/vault.json` — the format-v2 manifest: a random vault
///   DEK wrapped under the password-derived KEK (Argon2id). The
///   password itself is never stored in any recoverable form.
/// - `vault/vault.bitlock` — a small v2 verifier container.
///   Unlocking means unwrapping the vault DEK (password wrapper or
///   biometric wrapper — either one; alternative unlock, not
///   two-factor) and authenticating the verifier under it.
/// - `vault/files/<id>.bitlock` — one v2 container per stored
///   file. The `<id>` is random; name, MIME type, and creation
///   time live only inside the container's encrypted metadata.
/// - `vault/biometric.wrap` — the vault DEK wrapped by the
///   Android Keystore biometric key (opaque bytes from the
///   platform channel). Device-local: excluded from Android
///   backup and never uploaded by cloud backup.
/// - `vault/migration.json` — present only while a v1 → v2
///   migration is in progress; its presence makes the next
///   password unlock resume the migration, and biometric unlock
///   is refused until it completes.
/// - `vault/audit.log`, `vault/view-tmp/` — as before.
///
/// A pre-v2 (v1) vault is migrated on its first password unlock:
/// journal first, manifest second, then each container is
/// rewritten to a temp file, fully authenticated, swapped into
/// place (the v1 original is kept until that file's swap
/// commits), and only then is the journal removed. Interruption
/// at any point leaves a vault that either still opens as v1 or
/// resumes migration on the next password unlock — never neither.
/// If migration cannot run (for example, not enough free space),
/// the vault still unlocks as v1 for that session and migration
/// is retried on the next unlock; the user is never locked out
/// by an upgrade.
///
/// While unlocked, the vault DEK is held in memory and cleared by
/// [lock]. The password is held only during a migration session
/// (remaining v1 containers need it) and dropped when migration
/// completes or the vault locks.
class VaultStore {
  /// Creates a store rooted at [root]. [kdf] overrides the
  /// parameters used when *creating* wrappers (unwrapping always
  /// uses the stored parameters); it exists so tests can use fast
  /// parameters. [viewBytesLimit] overrides [maxViewBytes] for the
  /// same reason. [freeSpaceBytes] reports available storage for
  /// the migration pre-check (the app wires it to Android StatFs;
  /// null means unknown, and the check is skipped rather than
  /// blocking unlock). [onMigrationStep] is a test seam invoked
  /// at named migration/password-change steps; throwing from it
  /// simulates a crash at that point.
  VaultStore(
    this.root, {
    this.kdf = const KdfParams(),
    int? viewBytesLimit,
    this.freeSpaceBytes,
    this.onMigrationStep,
  }) : _viewBytesLimit = viewBytesLimit ?? maxViewBytes;

  /// Root directory that holds the vault (created on demand).
  final Directory root;

  /// KDF parameters used for wrappers this store creates.
  final KdfParams kdf;

  /// Available-storage probe for the migration free-space check.
  final Future<int?> Function()? freeSpaceBytes;

  /// Test seam: called at named steps during migration and
  /// password change. Null in production.
  final void Function(String step)? onMigrationStep;

  /// Largest plaintext, in bytes, that [readFileBytes] will decrypt
  /// into memory for the in-app viewers.
  static const int maxViewBytes = 64 * 1024 * 1024;

  final int _viewBytesLimit;

  List<int>? _vaultDek;
  List<int>? _vaultId;
  String? _password;
  AuditLogStore? _audit;
  final Map<String, DateTime> _lastAccessed = <String, DateTime>{};
  final Set<String> _reportedCorrupt = <String>{};

  Directory get _vaultDir => Directory('${root.path}/vault');

  Directory get _filesDir => Directory('${_vaultDir.path}/files');

  Directory get _viewTmpDir => Directory('${_vaultDir.path}/view-tmp');

  File get _verifierFile => File('${_vaultDir.path}/vault.bitlock');

  File get _manifestFile => File('${_vaultDir.path}/vault.json');

  File get _manifestBackupFile => File('${_vaultDir.path}/vault.json.bak');

  File get _journalFile => File('${_vaultDir.path}/migration.json');

  File get _biometricBlobFile => File('${_vaultDir.path}/biometric.wrap');

  /// Whether the vault is currently unlocked in this session.
  bool get isUnlocked => _vaultDek != null || _password != null;

  /// Whether a vault already exists under [root].
  Future<bool> hasVault() async =>
      await _verifierFile.exists() || await _manifestFile.exists();

  /// Whether a v1 → v2 migration is pending or in progress.
  Future<bool> get migrationPending => _journalFile.exists();

  /// Creates a new format-v2 vault protected by [password].
  /// Returns false when a vault already exists.
  Future<bool> createVault(String password) async {
    if (await hasVault()) {
      return false;
    }
    await _filesDir.create(recursive: true);
    final created = await createVaultManifest(password, kdf: kdf);
    final seed = File('${_vaultDir.path}/.seed');
    try {
      await _writeManifestAtomically(created.manifest);
      await seed.writeAsBytes(utf8.encode('bitlock-vault-v2'), flush: true);
      await encryptFileV2(
        seed.path,
        _verifierFile.path,
        created.dek,
        created.manifest.vaultId,
        filename: 'vault.bitlock',
        mimeType: 'application/x-bitlock-vault',
      );
    } on Object {
      created.dek.fillRange(0, created.dek.length, 0);
      // Creation failed part-way: remove any manifest/verifier so
      // hasVault() does not report a vault that can never unlock
      // and a retry is not rejected (Codex P2, PR #17).
      for (final partial in <File>[
        _manifestFile,
        _manifestBackupFile,
        File('${_manifestFile.path}.tmp'),
        _verifierFile,
      ]) {
        if (await partial.exists()) {
          await partial.delete();
        }
      }
      return false;
    } finally {
      if (await seed.exists()) {
        await seed.delete();
      }
    }
    _vaultDek = created.dek;
    _vaultId = created.manifest.vaultId;
    _audit = await _openAudit();
    await _audit!.append('Vault created', '');
    return true;
  }

  /// Unlocks with [password].
  ///
  /// Format-v2 vault: unwraps the vault DEK from the manifest and
  /// authenticates the verifier. Legacy v1 vault: verifies the
  /// password against the v1 verifier, then migrates to v2
  /// (resuming an interrupted migration when a journal exists).
  /// Returns false for a wrong password or no vault; a migration
  /// that cannot complete still returns true with a legacy
  /// session (see the class doc) rather than locking the user out.
  Future<bool> unlock(String password) async {
    if (!await hasVault()) {
      return false;
    }
    final manifest = await _loadManifest();
    if (manifest != null) {
      final List<int> dek;
      try {
        dek = await unwrapVaultDek(manifest, password);
      } on BitlockIntegrityException {
        return false;
      }
      _vaultDek = dek;
      _vaultId = manifest.vaultId;
      _password = password;
      _audit = await _openAudit();
      if (await _journalFile.exists()) {
        var done = false;
        try {
          done = await _runMigration(password, dek, manifest.vaultId);
        } on Object {
          // Interrupted migration: the journal stays and the
          // session continues with the password held; the next
          // unlock resumes. Never lock the user out over this.
          done = false;
        }
        if (done) {
          _password = null;
        }
      } else {
        // Verify the verifier under the unwrapped DEK. A manifest
        // that unwraps but a verifier that does not authenticate
        // means mixed/corrupt state; fail closed.
        try {
          if (await containerVersion(_verifierFile.path) == 2) {
            await readContainerInfoV2(
              _verifierFile.path,
              dek,
              manifest.vaultId,
            );
          }
        } on BitlockIntegrityException {
          lock();
          return false;
        }
        _password = null;
      }
      await _audit!.append('Vault opened', '');
      return true;
    }
    // Legacy v1 vault.
    try {
      await readContainerInfo(_verifierFile.path, password);
    } on BitlockIntegrityException {
      return false;
    }
    _password = password;
    _audit = await _openAudit();
    await _audit!.append('Vault opened', '');
    var migrated = false;
    try {
      migrated = await _migrateLegacyVault(password);
    } on Object {
      migrated = false;
    }
    if (migrated) {
      _password = null;
    }
    return true;
  }

  /// Unlocks with a vault DEK released by the biometric wrapper.
  ///
  /// The DEK is verified against the v2 verifier before the
  /// session starts, so a stale or transplanted blob fails
  /// closed. Refused while a migration journal exists: finishing
  /// migration needs the password for remaining v1 containers.
  /// Ownership of [dek] passes to the store on success; on
  /// failure it is cleared here.
  Future<bool> unlockWithVaultDek(List<int> dek) async {
    final manifest = await _loadManifest();
    if (manifest == null || await _journalFile.exists()) {
      dek.fillRange(0, dek.length, 0);
      return false;
    }
    try {
      await readContainerInfoV2(_verifierFile.path, dek, manifest.vaultId);
    } on Object {
      dek.fillRange(0, dek.length, 0);
      return false;
    }
    _vaultDek = dek;
    _vaultId = manifest.vaultId;
    _audit = await _openAudit();
    await _audit!.append('Vault opened', '');
    return true;
  }

  /// The vault id of the unlocked vault, for binding the
  /// biometric wrapper's AAD. Null while locked.
  List<int>? get vaultId => _vaultId == null ? null : List<int>.of(_vaultId!);

  /// A copy of the vault DEK for biometric enrolment (the Android
  /// layer wraps it under the Keystore biometric key). The caller
  /// must clear the copy. Null unless unlocked as format v2.
  List<int>? vaultDekForBiometricEnroll() =>
      _vaultDek == null ? null : List<int>.of(_vaultDek!);

  /// The vault id from the manifest, readable while locked so
  /// the biometric wrapper's AAD can be bound before unlock.
  /// Null for a legacy v1 vault or no vault.
  Future<List<int>?> manifestVaultId() async {
    final manifest = await _loadManifest();
    return manifest == null ? null : List<int>.of(manifest.vaultId);
  }

  /// Whether a biometric wrapped blob is stored on this device.
  Future<bool> hasBiometricBlob() => _biometricBlobFile.exists();

  /// Stores the biometric wrapped blob (opaque Keystore output).
  Future<void> saveBiometricBlob(List<int> blob) async {
    await _vaultDir.create(recursive: true);
    final temp = File('${_biometricBlobFile.path}.tmp');
    await temp.writeAsBytes(blob, flush: true);
    await temp.rename(_biometricBlobFile.path);
    await _audit?.append('Biometric unlock enabled', '');
  }

  /// Reads the biometric wrapped blob, or null when absent.
  Future<List<int>?> readBiometricBlob() async {
    if (!await _biometricBlobFile.exists()) {
      return null;
    }
    return _biometricBlobFile.readAsBytes();
  }

  /// Deletes the biometric wrapped blob (disable, or after the
  /// Keystore key was invalidated by an enrolment change). The
  /// password wrapper is untouched, so the vault always still
  /// opens with the password.
  Future<void> clearBiometricBlob({bool audit = true}) async {
    if (await _biometricBlobFile.exists()) {
      await _biometricBlobFile.delete();
    }
    if (audit) {
      await _audit?.append('Biometric unlock disabled', '');
    }
  }

  /// Changes the vault password: re-wraps the vault DEK under
  /// [newPassword] and atomically swaps the manifest. Containers
  /// and the biometric wrapper are untouched. Returns false when
  /// [currentPassword] does not unwrap the manifest.
  ///
  /// Crash behaviour: the new manifest is written to a temp file
  /// and verified, the old manifest is renamed aside, the temp
  /// file is renamed into place (the commit point), then the old
  /// copy is deleted. A crash before the commit point leaves the
  /// old password working (recovery restores the aside copy); a
  /// crash after it leaves the new password working. There is no
  /// point where neither works.
  Future<bool> changePassword(
    String currentPassword,
    String newPassword,
  ) async {
    // Refuse while a v1 -> v2 migration is pending: remaining v1
    // containers still need the old password, so re-wrapping only
    // the manifest would strand them (Codex P1, PR #17). Unlock
    // once to finish migration, then change the password.
    if (await _journalFile.exists()) {
      return false;
    }
    final manifest = await _loadManifest();
    if (manifest == null) {
      return false;
    }
    final List<int> dek;
    try {
      dek = await unwrapVaultDek(manifest, currentPassword);
    } on BitlockIntegrityException {
      return false;
    }
    try {
      final rewrapped = await rewrapVaultManifest(
        manifest,
        dek,
        newPassword,
        kdf: kdf,
      );
      // Verify the new wrapper before it can become live.
      final check = await unwrapVaultDek(rewrapped, newPassword);
      final matches = _bytesEqual(check, dek);
      check.fillRange(0, check.length, 0);
      if (!matches) {
        return false;
      }
      final temp = File('${_manifestFile.path}.tmp');
      await temp.writeAsString(jsonEncode(rewrapped.toJson()), flush: true);
      onMigrationStep?.call('password-change:temp-written');
      if (await _manifestBackupFile.exists()) {
        await _manifestBackupFile.delete();
      }
      await _manifestFile.rename(_manifestBackupFile.path);
      onMigrationStep?.call('password-change:old-aside');
      await temp.rename(_manifestFile.path);
      onMigrationStep?.call('password-change:committed');
      await _manifestBackupFile.delete();
      await _audit?.append('Vault password changed', '');
      return true;
    } finally {
      dek.fillRange(0, dek.length, 0);
    }
  }

  /// Locks the vault: clears the in-memory vault DEK and any
  /// migration-session password, and sweeps viewing temp files.
  void lock() {
    _vaultDek?.fillRange(0, _vaultDek!.length, 0);
    _vaultDek = null;
    _vaultId = null;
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
    _requireUnlocked();
    _seedLastAccessedFromAudit();
    final entries = <VaultEntry>[];
    if (await _filesDir.exists()) {
      await for (final entity in _filesDir.list()) {
        if (entity is! File || !entity.path.endsWith('.bitlock')) {
          continue;
        }
        final id = entity.uri.pathSegments.last.replaceAll('.bitlock', '');
        try {
          final info = await _containerInfo(entity.path);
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
  /// original [filename] and returns the new entry. New containers
  /// are format v2 whenever the vault DEK is available.
  Future<VaultEntry> importFile({
    required String sourcePath,
    required String filename,
  }) async {
    _requireUnlocked();
    await _filesDir.create(recursive: true);
    final id = _newId();
    final dest = File('${_filesDir.path}/$id.bitlock');
    if (_vaultDek != null && _vaultId != null) {
      await encryptFileV2(
        sourcePath,
        dest.path,
        _vaultDek!,
        _vaultId!,
        filename: filename,
      );
    } else {
      await encryptFile(
        sourcePath,
        dest.path,
        _password!,
        kdf: kdf,
        filename: filename,
      );
    }
    final info = await _containerInfo(dest.path);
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

  /// Fully decrypts [entry] into memory for viewing.
  Future<List<int>> readFileBytes(VaultEntry entry) async {
    _requireUnlocked();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await _containerInfo(file.path);
    if (info.plaintextLength > _viewBytesLimit) {
      throw VaultFileTooLargeException(info.plaintextLength);
    }
    final bytes = await _decryptBytes(file.path);
    await _recordView(entry.id);
    return bytes;
  }

  /// Opens [entry] for viewing, choosing the memory or temp-file
  /// path by size. See [VaultViewFile] for the temp-file contract.
  Future<VaultViewContent> openForViewing(VaultEntry entry) async {
    _requireUnlocked();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await _containerInfo(file.path);
    if (info.plaintextLength <= _viewBytesLimit) {
      final bytes = await _decryptBytes(file.path);
      await _recordView(entry.id);
      return VaultViewBytes(bytes);
    }
    await _viewTmpDir.create(recursive: true);
    final temp = File('${_viewTmpDir.path}/${_newId()}.tmp');
    await _decryptToFile(file.path, temp.path);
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
  /// how many were removed. Vault ciphertext is never touched.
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

  /// Decrypts [entry] to [destPath] (which must not already exist)
  /// and records the export.
  Future<void> exportFile(VaultEntry entry, String destPath) async {
    _requireUnlocked();
    await _decryptToFile('${_filesDir.path}/${entry.id}.bitlock', destPath);
    await _audit?.append('File exported', entry.id);
  }

  /// Deletes [entry]'s container.
  Future<void> deleteEntry(VaultEntry entry) async {
    _requireUnlocked();
    final file = File('${_filesDir.path}/${entry.id}.bitlock');
    if (await file.exists()) {
      await file.delete();
    }
    _lastAccessed.remove(entry.id);
    await _audit?.append('File deleted', entry.id);
  }

  /// Renames [entry] to [newName] via the core's metadata rewrite
  /// (v2 or v1 matching the container), swapped in through a
  /// backup name so an interrupted rename never duplicates or
  /// half-writes the entry.
  Future<VaultEntry> renameEntry(VaultEntry entry, String newName) async {
    _requireUnlocked();
    final trimmed = newName.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(newName, 'newName', 'Name must not be empty');
    }
    final source = File('${_filesDir.path}/${entry.id}.bitlock');
    final info = await _containerInfo(source.path);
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
    if (await containerVersion(source.path) == 2) {
      await renameContainerV2(
        source.path,
        temp.path,
        _vaultDek!,
        _vaultId!,
        newFilename: trimmed,
      );
    } else {
      await renameContainer(
        source.path,
        temp.path,
        _password!,
        newFilename: trimmed,
      );
    }
    try {
      final check = await _containerInfo(temp.path);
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

  /// Audit entries for display, newest first.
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

  // ------------------------------------------------------------------
  // Migration
  // ------------------------------------------------------------------

  /// Starts (or restarts) migration of a legacy v1 vault. Returns
  /// true when the vault is fully v2 afterwards.
  Future<bool> _migrateLegacyVault(String password) async {
    // Free-space pre-check: migration writes a second copy of
    // every container before swapping, so require the vault's
    // total size plus headroom when the probe can answer.
    final probe = freeSpaceBytes;
    if (probe != null) {
      final free = await probe();
      if (free != null) {
        var total = 0;
        await for (final entity in _vaultDir.list(recursive: true)) {
          if (entity is File && entity.path.endsWith('.bitlock')) {
            total += await entity.length();
          }
        }
        if (free < total + 1024 * 1024) {
          await _audit?.append('Vault migration deferred', '');
          return false;
        }
      }
    }
    final created = await createVaultManifest(password, kdf: kdf);
    try {
      await _writeJournal(created.manifest.vaultId, const <String>[]);
      onMigrationStep?.call('migration:journal-written');
      await _writeManifestAtomically(created.manifest);
      onMigrationStep?.call('migration:manifest-written');
    } on Object {
      created.dek.fillRange(0, created.dek.length, 0);
      rethrow;
    }
    _vaultDek = created.dek;
    _vaultId = created.manifest.vaultId;
    return _runMigration(password, created.dek, created.manifest.vaultId);
  }

  /// Migrates every remaining v1 container (verifier first), then
  /// removes the journal. Idempotent: containers already at v2
  /// are skipped, and leftovers from an interrupted per-file swap
  /// are reconciled before that file is touched again. Returns
  /// false when a container fails authentication — the journal
  /// stays, the session continues with the password held, and the
  /// next unlock retries.
  Future<bool> _runMigration(
    String password,
    List<int> dek,
    List<int> vaultId,
  ) async {
    final done = await _readJournalDone();
    final targets = <File>[_verifierFile];
    if (await _filesDir.exists()) {
      final files = <File>[];
      await for (final entity in _filesDir.list()) {
        if (entity is File && entity.path.endsWith('.bitlock')) {
          files.add(entity);
        }
      }
      files.sort((a, b) => a.path.compareTo(b.path));
      targets.addAll(files);
    }
    for (final target in targets) {
      final name = target.uri.pathSegments.last;
      await _reconcileSwapLeftovers(target, dek, vaultId);
      if (!await target.exists()) {
        continue;
      }
      if (await containerVersion(target.path) == 2) {
        if (!done.contains(name)) {
          done.add(name);
          await _writeJournal(vaultId, done);
        }
        continue;
      }
      final temp = File('${target.path}.v2tmp');
      if (await temp.exists()) {
        await temp.delete();
      }
      try {
        await migrateContainerV1ToV2(
          target.path,
          temp.path,
          password,
          dek,
          vaultId,
        );
        // Verify the migrated container before it can go live.
        await readContainerInfoV2(temp.path, dek, vaultId);
      } on BitlockIntegrityException {
        if (await temp.exists()) {
          await temp.delete();
        }
        await _audit?.append('Vault migration deferred', '');
        return false;
      }
      onMigrationStep?.call('migration:file-verified:$name');
      final backup = File('${target.path}.v1bak');
      if (await backup.exists()) {
        await backup.delete();
      }
      await target.rename(backup.path);
      onMigrationStep?.call('migration:old-aside:$name');
      try {
        await temp.rename(target.path);
      } on Object {
        await backup.rename(target.path);
        rethrow;
      }
      // Commit point for this file passed; the v1 copy may go.
      await backup.delete();
      done.add(name);
      await _writeJournal(vaultId, done);
      onMigrationStep?.call('migration:file-committed:$name');
    }
    await _journalFile.delete();
    await _audit?.append('Vault migrated to format v2', '');
    return true;
  }

  /// Reconciles an interrupted per-file swap for [target]:
  /// a leftover `.v1bak` with no live file means the swap stopped
  /// after the original was moved aside — restore the verified
  /// temp if it authenticates, otherwise restore the original.
  /// A leftover backup next to a live file is stale and removed.
  Future<void> _reconcileSwapLeftovers(
    File target,
    List<int> dek,
    List<int> vaultId,
  ) async {
    final backup = File('${target.path}.v1bak');
    final temp = File('${target.path}.v2tmp');
    if (!await backup.exists()) {
      return;
    }
    if (await target.exists()) {
      await backup.delete();
      return;
    }
    var tempValid = false;
    if (await temp.exists()) {
      try {
        await readContainerInfoV2(temp.path, dek, vaultId);
        tempValid = true;
      } on Object {
        tempValid = false;
      }
    }
    if (tempValid) {
      await temp.rename(target.path);
      await backup.delete();
    } else {
      if (await temp.exists()) {
        await temp.delete();
      }
      await backup.rename(target.path);
    }
  }

  Future<void> _writeJournal(List<int> vaultId, List<String> done) async {
    final temp = File('${_journalFile.path}.tmp');
    await temp.writeAsString(
      jsonEncode(<String, Object>{
        'version': 2,
        'vaultId': base64Encode(vaultId),
        'done': done,
      }),
      flush: true,
    );
    await temp.rename(_journalFile.path);
  }

  Future<List<String>> _readJournalDone() async {
    try {
      final decoded = jsonDecode(await _journalFile.readAsString());
      if (decoded is Map<String, dynamic> && decoded['done'] is List) {
        return (decoded['done'] as List).whereType<String>().toList();
      }
    } on Object {
      // A torn journal restarts bookkeeping; per-file state is
      // re-derived from container versions, so nothing is lost.
    }
    return <String>[];
  }

  // ------------------------------------------------------------------
  // Manifest persistence
  // ------------------------------------------------------------------

  /// Loads the manifest, recovering an interrupted password
  /// change: a missing/unparseable manifest with a `.bak` aside
  /// copy restores the aside copy (the change never committed);
  /// a parseable manifest makes any aside copy stale.
  Future<VaultManifest?> _loadManifest() async {
    VaultManifest? manifest;
    if (await _manifestFile.exists()) {
      try {
        manifest = VaultManifest.fromJson(
          jsonDecode(await _manifestFile.readAsString()),
        );
      } on Object {
        manifest = null;
      }
    }
    if (manifest == null && await _manifestBackupFile.exists()) {
      if (await _manifestFile.exists()) {
        await _manifestFile.delete();
      }
      final temp = File('${_manifestFile.path}.tmp');
      if (await temp.exists()) {
        await temp.delete();
      }
      await _manifestBackupFile.rename(_manifestFile.path);
      try {
        manifest = VaultManifest.fromJson(
          jsonDecode(await _manifestFile.readAsString()),
        );
      } on Object {
        manifest = null;
      }
    } else if (manifest != null && await _manifestBackupFile.exists()) {
      await _manifestBackupFile.delete();
    }
    return manifest;
  }

  Future<void> _writeManifestAtomically(VaultManifest manifest) async {
    await _vaultDir.create(recursive: true);
    final temp = File('${_manifestFile.path}.tmp');
    await temp.writeAsString(jsonEncode(manifest.toJson()), flush: true);
    await temp.rename(_manifestFile.path);
  }

  // ------------------------------------------------------------------
  // Container dispatch (mixed v1/v2 during migration)
  // ------------------------------------------------------------------

  Future<BitlockContainerInfo> _containerInfo(String path) async {
    if (await containerVersion(path) == 2) {
      return readContainerInfoV2(path, _vaultDek!, _vaultId!);
    }
    return readContainerInfo(path, _password!);
  }

  Future<List<int>> _decryptBytes(String path) async {
    if (await containerVersion(path) == 2) {
      return decryptToBytesV2(path, _vaultDek!, _vaultId!);
    }
    return decryptToBytes(path, _password!);
  }

  Future<void> _decryptToFile(String path, String destPath) async {
    if (await containerVersion(path) == 2) {
      await decryptFileV2(path, destPath, _vaultDek!, _vaultId!);
    } else {
      await decryptFile(path, destPath, _password!);
    }
  }

  Future<void> _recordView(String entryId) async {
    _lastAccessed[entryId] = DateTime.now();
    await _audit?.append('File viewed', entryId);
  }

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

  void _requireUnlocked() {
    if (!isUnlocked) {
      throw StateError('Vault is locked');
    }
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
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
