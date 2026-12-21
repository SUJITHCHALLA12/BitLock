import 'dart:convert';
import 'dart:io';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:crypto/crypto.dart' as crypto;

import 'cloud_config.dart';
import 'cloud_session_store.dart';
import 'cloud_transport.dart';
import 'supabase_rest_client.dart';

/// A backed-up vault container, as shown in Settings → Cloud
/// backup: opaque id, size, and date only — the same fields the
/// server itself holds.
class CloudObjectInfo {
  /// Creates backup info.
  const CloudObjectInfo({
    required this.id,
    required this.sizeBytes,
    required this.createdAt,
    this.label,
  });

  /// Index row id (opaque UUID).
  final String id;

  /// The local container file name (opaque random id), when the
  /// object is a vault container.
  final String? label;

  /// Ciphertext size in bytes.
  final int sizeBytes;

  /// When this backup object was first recorded.
  final DateTime createdAt;
}

/// The outcome of a vault backup run.
class CloudBackupResult {
  /// Creates a backup result.
  const CloudBackupResult({required this.files, required this.totalBytes});

  /// How many containers were uploaded.
  final int files;

  /// Total ciphertext bytes uploaded.
  final int totalBytes;
}

/// Whether an explicit connection attempt ([CloudService.connect])
/// established this install's cloud session.
enum CloudConnectionState {
  /// The build carries no cloud configuration.
  notConfigured,

  /// A session exists: the project answered and this install is
  /// signed in (fresh sign-in or a refreshed stored session).
  connected,

  /// The attempt failed; [CloudConnectResult.message] carries the
  /// reason in the same secret-free wording cloud actions use.
  failed,
}

/// The outcome of [CloudService.connect]: the connection status
/// the Settings → Cloud section renders, so "cloud is on" is a
/// claim the screen has actually checked (DECISIONS #18).
class CloudConnectResult {
  const CloudConnectResult._(this.state, {this.userId, this.message});

  /// The build has no cloud configuration.
  const CloudConnectResult.notConfigured()
      : this._(CloudConnectionState.notConfigured);

  /// The session is established for anonymous account [userId].
  const CloudConnectResult.connected(String userId)
      : this._(CloudConnectionState.connected, userId: userId);

  /// The attempt failed with the user-facing [message].
  const CloudConnectResult.failed(String message)
      : this._(CloudConnectionState.failed, message: message);

  /// Which of the three states the attempt ended in.
  final CloudConnectionState state;

  /// The anonymous account's user id, when connected.
  final String? userId;

  /// The failure reason, when failed.
  final String? message;

  /// Whether cloud actions can reach the server right now.
  bool get isConnected => state == CloudConnectionState.connected;
}

/// The outcome of uploading one share package for a recipient.
class CloudShareUpload {
  /// Creates an upload result.
  const CloudShareUpload({
    required this.objectId,
    required this.code,
    required this.credential,
  });

  /// Index row id of the uploaded package.
  final String objectId;

  /// The share code to give the recipient:
  /// `<object-id>.<relay-credential>`. For a token share the
  /// credential in the code is the share token itself; for a
  /// passcode share it is a separate download-only token and the
  /// passcode is still needed to open the package.
  final String code;

  /// The relay credential carried by [code].
  final String credential;
}

/// The outcome of fetching a share package with a share code.
class CloudShareFetch {
  /// Creates a fetch result.
  const CloudShareFetch({required this.file, required this.credential});

  /// The downloaded package (ciphertext) in app-private storage,
  /// ready for the existing local redeem flow.
  final File file;

  /// The relay credential from the share code. When the share is a
  /// token share this is the share credential itself; when it is a
  /// passcode share it only authorised the download and the
  /// passcode is still required to open the package.
  final String credential;
}

/// Parses and formats cloud share codes.
///
/// A code is `<object-id>.<relay-credential>`: the object id is a
/// UUID, the credential is base64url without padding, and neither
/// half can contain a dot — so the split is unambiguous. The code
/// is a capability: treat it like the share link (DECISIONS #15).
abstract final class CloudShareCode {
  /// Formats a share code from its two halves.
  static String format(String objectId, String credential) =>
      '$objectId.$credential';

  /// Splits [raw] into `(objectId, credential)`, or returns null
  /// when the input is not a well-formed share code. Surrounding
  /// whitespace is ignored.
  static ({String objectId, String credential})? parse(String raw) {
    final code = raw.trim();
    final dot = code.indexOf('.');
    if (dot <= 0 || dot == code.length - 1) {
      return null;
    }
    final objectId = code.substring(0, dot);
    final credential = code.substring(dot + 1);
    final uuidShape = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
      r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    if (!uuidShape.hasMatch(objectId)) {
      return null;
    }
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(credential)) {
      return null;
    }
    return (objectId: objectId, credential: credential);
  }
}

/// The cloud operations the UI calls: vault backup and restore,
/// and the share relay (upload / fetch / revoke).
///
/// Everything this service sends is ciphertext produced by the
/// existing local flows — it reads container and package files
/// from disk and streams them; it never sees a password, a key, or
/// a plaintext byte (Phase 4 plan; DECISIONS #16). Backup and
/// restore work on the vault's on-disk layout directly and need no
/// unlock, because they copy ciphertext.
///
/// Format v2 (issue #12): the vault manifest (`vault.json`, the
/// vault DEK wrapped under the password KEK) is backed up with
/// the containers — without it a restored v2 vault could not be
/// opened by any password. It holds no plaintext secret. The
/// biometric wrapped blob is never uploaded: its Keystore key
/// cannot leave the device, so the blob would be dead weight and
/// a needless copy.
class CloudService {
  /// Creates a service over [client], rooted at [root] (the same
  /// root the vault and share stores use).
  CloudService({required this.client, required this.root});

  /// Builds the production service from the build's dart-defines.
  factory CloudService.fromEnvironment(Directory root) {
    final config = CloudConfig.fromEnvironment();
    final client = SupabaseRestClient(
      config: config,
      transport: HttpCloudTransport(),
      sessionStore: CloudSessionStore(File('${root.path}/cloud-session.json')),
    );
    return CloudService(client: client, root: root);
  }

  /// The REST client (also carries the build's configuration).
  final SupabaseRestClient client;

  /// App root directory that holds the vault and share data.
  final Directory root;

  /// Whether this build carries cloud configuration at all.
  bool get isConfigured => client.config.isConfigured;

  /// Establishes this install's anonymous session NOW — signing in
  /// or refreshing as needed — and reports the outcome, instead of
  /// leaving sign-in to happen invisibly inside whichever cloud
  /// action runs first.
  ///
  /// Settings calls this the moment the user turns cloud on (and
  /// when the screen opens with cloud already on), so the status
  /// it shows is a checked fact: before this existed, "cloud is
  /// on" only meant a settings flag, and an install could sit
  /// enabled for weeks without ever reaching the server — the
  /// owner's project showed zero accounts ever created while the
  /// app looked configured (phase-4-cloud-fix report).
  Future<CloudConnectResult> connect() async {
    if (!isConfigured) {
      return const CloudConnectResult.notConfigured();
    }
    try {
      final session = await client.ensureSession();
      return CloudConnectResult.connected(session.userId);
    } on CloudException catch (e) {
      return CloudConnectResult.failed(e.message);
    }
  }

  Directory get _vaultDir => Directory('${root.path}/vault');

  Directory get _downloadsDir => Directory('${root.path}/cloud-downloads');

  File get _uploadsFile => File('${root.path}/cloud-uploads.json');

  // ------------------------------------------------------------------
  // Vault backup / restore
  // ------------------------------------------------------------------

  /// Uploads the vault's encrypted containers exactly as they are
  /// on disk — the format-v2 manifest (when present), the verifier,
  /// and every file container — streamed, one index row each. The
  /// audit log, settings, share records, migration journal, and
  /// biometric blob are local-only and are never uploaded. Throws
  /// [CloudException] when there is no vault or the cloud is
  /// unreachable.
  Future<CloudBackupResult> backupVault() async {
    _requireConfigured();
    // Refuse while a v1 -> v2 migration is pending: the journal
    // is never uploaded, so a restore of the mixed v1/v2 set
    // could not resume migration and v1 files would be stranded
    // (Codex P1, PR #17).
    if (await File('${_vaultDir.path}/migration.json').exists()) {
      throw const CloudException(
        CloudErrorKind.local,
        'Vault migration is still in progress. Unlock the vault '
        'to finish it before backing up.',
      );
    }
    final containers = await _containerFiles();
    if (containers.isEmpty) {
      throw const CloudException(
        CloudErrorKind.local,
        'There is no vault on this device to back up.',
      );
    }
    final userId = await client.currentUserId();
    var totalBytes = 0;
    final existing = await client.listObjects(kind: 'vault');
    final byLabel = <String, CloudObjectRow>{
      for (final row in existing)
        if (row.label != null) row.label!: row,
    };
    for (final file in containers) {
      final label = file.uri.pathSegments.last;
      final length = await file.length();
      await client.uploadObject(
        '$userId/$label',
        file.openRead(),
        length,
        upsert: true,
      );
      final row = byLabel[label];
      if (row == null) {
        await client.insertObject(
          id: newObjectId(),
          kind: 'vault',
          label: label,
          sizeBytes: length,
        );
      } else if (row.sizeBytes != length) {
        await client.updateObject(row.id, <String, Object?>{
          'size_bytes': length,
        });
      }
      totalBytes += length;
    }
    return CloudBackupResult(files: containers.length, totalBytes: totalBytes);
  }

  /// This account's backed-up vault containers, newest first.
  Future<List<CloudObjectInfo>> listBackups() async {
    _requireConfigured();
    final rows = await client.listObjects(kind: 'vault');
    return rows
        .map(
          (row) => CloudObjectInfo(
            id: row.id,
            label: row.label,
            sizeBytes: row.sizeBytes,
            createdAt: row.createdAt,
          ),
        )
        .toList(growable: false);
  }

  /// Downloads the account's vault backup and makes it this
  /// device's vault.
  ///
  /// The full set is staged first and every file is screened
  /// (expected size, container magic and version, manifest shape)
  /// before anything is swapped. A backup containing format-v2
  /// containers without the manifest is refused: it could never
  /// be opened. The current `vault/` directory is then moved
  /// aside intact to `vault-replaced-<timestamp>/` — ciphertext is
  /// never destroyed (AGENTS.md failure rules) — and the staged
  /// set becomes `vault/`. Its audit log starts fresh: the old
  /// one stays with the replaced directory, and the log's entry
  /// IDs belong to the replaced vault. The caller locks the app
  /// afterwards; the existing unlock flow, with the backup's vault
  /// password, takes it from there. Biometric unlock does not
  /// survive a restore (its key is device-local) and must be
  /// re-enrolled.
  Future<void> restoreBackup() async {
    _requireConfigured();
    final rows = await client.listObjects(kind: 'vault');
    final userId = await client.currentUserId();
    var hasVerifier = false;
    var hasManifest = false;
    for (final row in rows) {
      final label = row.label;
      if (label == null || !_isContainerLabel(label)) {
        throw const CloudException(
          CloudErrorKind.local,
          'The cloud backup contains an unexpected entry and was '
          'not restored.',
        );
      }
      hasVerifier = hasVerifier || label == 'vault.bitlock';
      hasManifest = hasManifest || label == 'vault.json';
    }
    if (rows.isEmpty || !hasVerifier) {
      throw const CloudException(
        CloudErrorKind.notFound,
        'No cloud backup of a vault was found for this install.',
      );
    }
    final staging = Directory('${root.path}/restore-staging');
    if (await staging.exists()) {
      await staging.delete(recursive: true);
    }
    await Directory('${staging.path}/files').create(recursive: true);
    var sawV2Container = false;
    try {
      for (final row in rows) {
        final label = row.label!;
        final dest = label == 'vault.bitlock' || label == 'vault.json'
            ? File('${staging.path}/$label')
            : File('${staging.path}/files/$label');
        await client.downloadObject('$userId/$label', dest);
        if (await dest.length() != row.sizeBytes) {
          throw const CloudException(
            CloudErrorKind.local,
            'A downloaded backup file failed its checks and the '
            'restore was stopped. Your current vault is untouched.',
          );
        }
        if (label == 'vault.json') {
          if (!await _looksLikeManifest(dest)) {
            throw const CloudException(
              CloudErrorKind.local,
              'A downloaded backup file failed its checks and the '
              'restore was stopped. Your current vault is untouched.',
            );
          }
        } else {
          final version = await _containerVersionOrNull(dest);
          if (version == null) {
            throw const CloudException(
              CloudErrorKind.local,
              'A downloaded backup file failed its checks and the '
              'restore was stopped. Your current vault is untouched.',
            );
          }
          sawV2Container = sawV2Container || version == 2;
        }
      }
      if (sawV2Container && !hasManifest) {
        throw const CloudException(
          CloudErrorKind.local,
          'The cloud backup is missing its vault manifest and '
          'could not be opened, so it was not restored. Your '
          'current vault is untouched.',
        );
      }
    } on Object {
      if (await staging.exists()) {
        await staging.delete(recursive: true);
      }
      rethrow;
    }
    if (await _vaultDir.exists()) {
      final stamp = DateTime.now()
          .toUtc()
          .toIso8601String()
          .replaceAll(':', '')
          .replaceAll('.', '');
      await _vaultDir.rename('${root.path}/vault-replaced-$stamp');
    }
    await staging.rename(_vaultDir.path);
  }

  // ------------------------------------------------------------------
  // Share relay
  // ------------------------------------------------------------------

  /// Uploads an existing share package for its recipient.
  ///
  /// [relayCredential] is the capability the recipient's fetch is
  /// checked against (as its SHA-256 — the credential itself is
  /// never sent or stored). For a token share, pass the share
  /// token, so the resulting share code both fetches and opens
  /// the package. For a passcode share, omit it: a fresh random
  /// relay token is generated, which authorises the download
  /// only — the passcode is still what opens the package, so a
  /// low-entropy passcode hash is never the cloud capability.
  Future<CloudShareUpload> uploadSharePackage({
    required File packageFile,
    String? relayCredential,
    DateTime? expiresAt,
  }) async {
    _requireConfigured();
    if (!await packageFile.exists()) {
      throw const CloudException(
        CloudErrorKind.local,
        'The share package is missing on this device.',
      );
    }
    final credential = relayCredential ?? _newToken();
    final verifier = _verifierFor(credential);
    final length = await packageFile.length();
    try {
      await client.uploadObject(
        'share/$verifier.bitlock',
        packageFile.openRead(),
        length,
      );
    } on CloudException catch (e) {
      // The package bytes are immutable per credential: an object
      // already there under this capability name is the same
      // package, so a conflict simply means a re-upload.
      if (e.kind != CloudErrorKind.conflict) {
        rethrow;
      }
    }
    final objectId = newObjectId();
    try {
      await client.insertObject(
        id: objectId,
        kind: 'share',
        sizeBytes: length,
        verifierHash: verifier,
        expiresAt: expiresAt,
      );
      return CloudShareUpload(
        objectId: objectId,
        code: CloudShareCode.format(objectId, credential),
        credential: credential,
      );
    } on CloudException catch (e) {
      if (e.kind != CloudErrorKind.conflict) {
        rethrow;
      }
    }
    // A row with this verifier already exists. When it is ours
    // (visible under RLS), refresh it and reuse its id; when it
    // belongs to another install the code cannot be issued.
    final rows = await client.listObjects(kind: 'share');
    for (final row in rows) {
      if (row.verifierHash == verifier) {
        await client.updateObject(row.id, <String, Object?>{
          'size_bytes': length,
          'expires_at': expiresAt?.toUtc().toIso8601String(),
          'revoked': false,
        });
        return CloudShareUpload(
          objectId: row.id,
          code: CloudShareCode.format(row.id, credential),
          credential: credential,
        );
      }
    }
    throw const CloudException(
      CloudErrorKind.conflict,
      'That share package is already uploaded.',
    );
  }

  /// Fetches the share package identified by [code] into
  /// app-private storage and returns it with the code's relay
  /// credential. The package is still the encrypted Phase 3
  /// container — opening it is the existing local redeem flow's
  /// job, unchanged.
  Future<CloudShareFetch> fetchSharePackage(String code) async {
    _requireConfigured();
    final parsed = CloudShareCode.parse(code);
    if (parsed == null) {
      throw const CloudException(
        CloudErrorKind.local,
        'That does not look like a BitLock share code.',
      );
    }
    final ref = await client.fetchShareObject(
      parsed.objectId,
      _verifierFor(parsed.credential),
    );
    if (ref == null) {
      throw const CloudException(
        CloudErrorKind.notFound,
        'That share code did not match a share package. It may '
        'have expired or been revoked.',
      );
    }
    final dest = File('${_downloadsDir.path}/${parsed.objectId}.bitlock');
    await client.downloadObject(ref.storagePath, dest);
    if (await dest.length() != ref.sizeBytes) {
      await dest.delete();
      throw const CloudException(
        CloudErrorKind.local,
        'The downloaded share package was incomplete.',
      );
    }
    return CloudShareFetch(file: dest, credential: parsed.credential);
  }

  /// Records that [grantId]'s package was uploaded as [objectId],
  /// so a later revocation can reach the cloud copy. Only opaque
  /// ids are stored — never a credential.
  Future<void> noteShareUpload(String grantId, String objectId) async {
    final records = await _loadUploads();
    records.removeWhere((r) => r['grantId'] == grantId);
    records.add(<String, Object>{
      'grantId': grantId,
      'objectId': objectId,
      'at': DateTime.now().toUtc().toIso8601String(),
    });
    await _saveUploads(records);
  }

  /// Revokes the cloud copy of [grantId]'s share, when this device
  /// recorded uploading one: the row is marked revoked (the fetch
  /// RPC stops handing out its path) and the stored object is
  /// deleted. Best-effort by design — returns false when there was
  /// nothing to revoke or the cloud could not be reached, and the
  /// local revocation stands either way. A package a recipient
  /// already downloaded is governed by DECISIONS #15, unchanged.
  Future<bool> revokeShareForGrant(String grantId) async {
    if (!isConfigured) {
      return false;
    }
    final records = await _loadUploads();
    String? objectId;
    for (final record in records) {
      if (record['grantId'] == grantId) {
        objectId = record['objectId'] as String?;
      }
    }
    if (objectId == null) {
      return false;
    }
    try {
      final rows = await client.listObjects(kind: 'share');
      for (final row in rows) {
        if (row.id == objectId) {
          await client.updateObject(row.id, <String, Object?>{
            'revoked': true,
          });
          final verifier = row.verifierHash;
          if (verifier != null) {
            await client.deleteObject('share/$verifier.bitlock');
          }
          return true;
        }
      }
    } on CloudException {
      return false;
    }
    return false;
  }

  /// Deletes fetched share packages from app-private storage and
  /// returns how many were removed. Called by the settings
  /// clear-temporary-files action alongside the vault's own sweep.
  Future<int> clearDownloads() async {
    var cleared = 0;
    if (await _downloadsDir.exists()) {
      await for (final entity in _downloadsDir.list()) {
        if (entity is File) {
          await entity.delete();
          cleared++;
        }
      }
    }
    return cleared;
  }

  // ------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------

  void _requireConfigured() {
    if (!isConfigured) {
      throw const CloudException(
        CloudErrorKind.notConfigured,
        'Cloud is not configured in this build.',
      );
    }
  }

  /// The vault's backup files: the format-v2 manifest (when
  /// present), the verifier, plus every file container, sorted by
  /// name so runs are deterministic. The biometric blob and the
  /// migration journal are deliberately never included.
  Future<List<File>> _containerFiles() async {
    final files = <File>[];
    final manifest = File('${_vaultDir.path}/vault.json');
    if (await manifest.exists()) {
      files.add(manifest);
    }
    final verifier = File('${_vaultDir.path}/vault.bitlock');
    if (await verifier.exists()) {
      files.add(verifier);
    }
    final filesDir = Directory('${_vaultDir.path}/files');
    if (await filesDir.exists()) {
      await for (final entity in filesDir.list()) {
        if (entity is File && entity.path.endsWith('.bitlock')) {
          files.add(entity);
        }
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  static bool _isContainerLabel(String label) {
    if (label == 'vault.bitlock' || label == 'vault.json') {
      return true;
    }
    return RegExp(r'^[0-9a-f]{32}\.bitlock$').hasMatch(label);
  }

  /// Cheap structural screen for a downloaded container: magic and
  /// version bytes only (v1 or v2). Authentication is the unlock
  /// flow's job, with the vault password — this check exists to
  /// catch a wrong or truncated download before it replaces
  /// anything. Returns the version, or null when not a container.
  static Future<int?> _containerVersionOrNull(File file) async {
    final handle = await file.open();
    try {
      final head = await handle.read(5);
      if (head.length < 5) {
        return null;
      }
      for (var i = 0; i < 4; i++) {
        if (head[i] != BitlockFormat.magic[i]) {
          return null;
        }
      }
      return head[4] == 1 || head[4] == 2 ? head[4] : null;
    } finally {
      await handle.close();
    }
  }

  /// Structural screen for a downloaded format-v2 manifest: it
  /// must parse as a [VaultManifest]. Unwrapping it still needs
  /// the vault password at unlock time.
  static Future<bool> _looksLikeManifest(File file) async {
    try {
      // Bound the size before parsing: a real manifest is a few
      // hundred bytes; reject anything oversized unread.
      if (await file.length() > 64 * 1024) {
        return false;
      }
      VaultManifest.fromJson(jsonDecode(await file.readAsString()));
      return true;
    } on Object {
      return false;
    }
  }

  static String _verifierFor(String credential) =>
      crypto.sha256.convert(utf8.encode(credential)).toString();

  static String _newToken() {
    final encoded = base64UrlEncode(secureRandomBytes(32));
    return encoded.replaceAll('=', '');
  }

  Future<List<Map<String, Object>>> _loadUploads() async {
    try {
      if (!await _uploadsFile.exists()) {
        return <Map<String, Object>>[];
      }
      final decoded = jsonDecode(await _uploadsFile.readAsString());
      if (decoded is! List) {
        return <Map<String, Object>>[];
      }
      return decoded
          .whereType<Map<String, dynamic>>()
          .map((m) => m.cast<String, Object>())
          .toList();
    } on Object {
      return <Map<String, Object>>[];
    }
  }

  Future<void> _saveUploads(List<Map<String, Object>> records) async {
    await _uploadsFile.parent.create(recursive: true);
    final temp = File('${_uploadsFile.path}.tmp');
    await temp.writeAsString(jsonEncode(records), flush: true);
    await temp.rename(_uploadsFile.path);
  }
}

/// A random UUID (version 4) from the platform CSPRNG, for cloud
/// object ids. Ids are opaque; the version/variant bits are set so
/// the value is a well-formed UUID for the database column.
String newObjectId() {
  final bytes = secureRandomBytes(16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}
