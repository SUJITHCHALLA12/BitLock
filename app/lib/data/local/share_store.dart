import 'dart:convert';
import 'dart:io';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:crypto/crypto.dart' as crypto;

import '../../features/share/share_models.dart';
import '../../features/vault/vault_entry.dart';
import 'vault_store.dart';

/// Outcome of a local redemption attempt.
enum ShareRedeemOutcome {
  /// The package decrypted and the file was imported.
  success,

  /// The grant (known to this device) passed its expiry time.
  expired,

  /// The grant (known to this device) was revoked by its owner.
  revoked,

  /// The grant (known to this device) reached its access limit.
  exhausted,

  /// The package is missing or is not a BitLock container.
  invalid,

  /// The credential did not authenticate the package (wrong
  /// passcode or token, or the package is damaged).
  authFailed,
}

/// A completed share creation: the recorded grant, the link to
/// give the recipient, and the package file to send them.
class ShareCreation {
  /// Creates a share-creation result.
  const ShareCreation({
    required this.grant,
    required this.link,
    required this.packageFile,
  });

  /// The recorded grant (status computed at creation time).
  final ShareGrant grant;

  /// The share link. For a passcode share this carries only the
  /// grant id; for a token share it carries the token itself and
  /// is shown once — only its hash is persisted.
  final String link;

  /// The encrypted share package, kept in the shares directory
  /// until the grant is revoked.
  final File packageFile;
}

/// The result of redeeming a share package.
class ShareRedeem {
  /// Creates a redeem result.
  const ShareRedeem(this.outcome, {this.entry});

  /// What happened.
  final ShareRedeemOutcome outcome;

  /// The vault entry created by the import, on success only.
  final VaultEntry? entry;
}

/// Local sharing: encrypted share packages plus the grant records
/// for them, with no backend involved (DECISIONS #15).
///
/// Creating a share decrypts the vault entry to a temp file in the
/// app-private `share-tmp` directory, re-encrypts it with the
/// core's password-based container under a share credential, and
/// deletes the temp file. The credential is the owner's passcode
/// when one is set, or a fresh 256-bit random token otherwise;
/// only the credential's SHA-256 hash is ever persisted, in
/// `shares.json` next to the packages in `shares/`.
///
/// The records hold no file metadata either (DECISIONS #11): a
/// grant stores the vault entry's id, and display names are
/// resolved in memory from the unlocked vault's entry list — the
/// same pattern the audit log uses.
///
/// Redeeming decrypts a package on-device with the supplied
/// credential and imports the plaintext into the redeemer's vault.
/// When this device holds the grant record (always true on the
/// owner's device), expiry, revocation, and the access limit are
/// checked before decryption and a successful redemption is
/// counted. A package that has left this device is governed by
/// possession of the credential alone — see DECISIONS #15 for the
/// stated limits of the local model.
class ShareStore {
  /// Creates a store rooted at [root] (the same root the
  /// [VaultStore] uses). [kdf] overrides the parameters used when
  /// *creating* share packages (decryption always uses the
  /// parameters stored in each package's header); it exists so
  /// tests can use fast parameters and defaults to production
  /// strength, mirroring [VaultStore].
  ShareStore(this.root, {this.kdf = const KdfParams()});

  /// Root directory that holds the vault and the share data.
  final Directory root;

  /// KDF parameters used for share packages this store creates.
  final KdfParams kdf;

  Directory get _sharesDir => Directory('${root.path}/shares');

  Directory get _shareTmpDir => Directory('${root.path}/share-tmp');

  File get _recordsFile => File('${root.path}/shares.json');

  /// The owner's grants, newest first, with each status computed
  /// against the current time and recorded access count. Display
  /// names are resolved from [namesById] (entry id → name, built
  /// from the unlocked vault's entries); a grant whose entry is
  /// no longer in the vault shows a fallback label.
  Future<List<ShareGrant>> grants({
    Map<String, String> namesById = const <String, String>{},
  }) async {
    final _ShareData data = await _load();
    final DateTime now = DateTime.now();
    final List<ShareGrant> grants = data.grants
        .map((_ShareRecord r) => r.toGrant(now, namesById))
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return grants;
  }

  /// Files this device has received through share redemption,
  /// newest first, for the Received tab's "Shared with you" list.
  /// Names resolve from [namesById] exactly as in [grants].
  Future<List<ShareGrant>> receivedShares({
    Map<String, String> namesById = const <String, String>{},
  }) async {
    final _ShareData data = await _load();
    final List<ShareGrant> received = data.received
        .map(
          (_ReceivedRecord r) => ShareGrant(
            id: r.id,
            fileName: namesById[r.entryId] ?? 'Received file',
            createdAt: r.redeemedAt,
            status: ShareStatus.active,
            permission: SharePermission.viewAndExport,
            accessCount: 1,
          ),
        )
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return received;
  }

  /// Creates a share package for [entry] from [draft] and records
  /// the grant. The vault must be unlocked. Throws on any failure;
  /// a failed creation records nothing.
  Future<ShareCreation> createShare({
    required VaultStore vault,
    required VaultEntry entry,
    required ShareDraft draft,
  }) async {
    final String credential = draft.hasPasscode ? draft.passcode! : _newToken();
    final String id = _newShareId();
    await _sharesDir.create(recursive: true);
    await _shareTmpDir.create(recursive: true);
    final File plain = File('${_shareTmpDir.path}/$id.plain');
    final File package = File('${_sharesDir.path}/$id.bitlock');
    try {
      await vault.exportFile(entry, plain.path);
      await encryptFile(
        plain.path,
        package.path,
        credential,
        kdf: kdf,
        filename: entry.name,
      );
    } finally {
      if (await plain.exists()) {
        await plain.delete();
      }
    }
    final _ShareRecord record = _ShareRecord(
      id: id,
      entryId: entry.id,
      createdAt: DateTime.now(),
      expiresAt: draft.expiresAt,
      accessLimit: draft.accessLimit,
      accessCount: 0,
      permission: draft.permission,
      hasPasscode: draft.hasPasscode,
      revoked: false,
      credentialHash: _hash(credential),
      packageFile: '$id.bitlock',
    );
    final _ShareData data = await _load();
    data.grants.add(record);
    await _save(data);
    return ShareCreation(
      grant: record.toGrant(
        DateTime.now(),
        <String, String>{entry.id: entry.name},
      ),
      link: draft.hasPasscode
          ? 'bitlock://share/$id'
          : 'bitlock://share/$credential',
      packageFile: package,
    );
  }

  /// Redeems the share package at [packagePath] with [credential],
  /// importing the file into [vault] (which must be unlocked).
  ///
  /// When this device holds the grant record for the credential,
  /// revoked, expired, and exhausted grants are refused before any
  /// decryption, and a successful redemption is counted against
  /// the grant. A wrong credential fails authentication through the
  /// core and imports nothing.
  Future<ShareRedeem> redeem({
    required VaultStore vault,
    required String packagePath,
    required String credential,
  }) async {
    final _ShareData data = await _load();
    final String hash = _hash(credential);
    _ShareRecord? record;
    for (final _ShareRecord r in data.grants) {
      if (r.credentialHash == hash) {
        record = r;
        break;
      }
    }
    if (record != null) {
      switch (record.statusAt(DateTime.now())) {
        case ShareStatus.revoked:
          return const ShareRedeem(ShareRedeemOutcome.revoked);
        case ShareStatus.expired:
          return const ShareRedeem(ShareRedeemOutcome.expired);
        case ShareStatus.exhausted:
          return const ShareRedeem(ShareRedeemOutcome.exhausted);
        case ShareStatus.active:
        case ShareStatus.pending:
          break;
      }
    }
    if (!await File(packagePath).exists()) {
      return const ShareRedeem(ShareRedeemOutcome.invalid);
    }
    await _shareTmpDir.create(recursive: true);
    final File plain = File('${_shareTmpDir.path}/${_newShareId()}.plain');
    final BitlockMetadata metadata;
    try {
      metadata = await decryptFile(packagePath, plain.path, credential);
    } on BitlockIntegrityException {
      return const ShareRedeem(ShareRedeemOutcome.authFailed);
    } on FileSystemException {
      return const ShareRedeem(ShareRedeemOutcome.invalid);
    }
    try {
      final VaultEntry entry = await vault.importFile(
        sourcePath: plain.path,
        filename: metadata.filename,
      );
      if (record != null) {
        record.accessCount += 1;
      }
      data.received.add(
        _ReceivedRecord(
          id: _newShareId(),
          entryId: entry.id,
          redeemedAt: DateTime.now(),
        ),
      );
      await _save(data);
      return ShareRedeem(ShareRedeemOutcome.success, entry: entry);
    } finally {
      if (await plain.exists()) {
        await plain.delete();
      }
    }
  }

  /// Revokes the grant [grantId]: marks it revoked and deletes the
  /// package copy kept on this device. Returns false when no such
  /// grant exists. Packages already sent are not recalled — see
  /// DECISIONS #15.
  Future<bool> revoke(String grantId) async {
    final _ShareData data = await _load();
    _ShareRecord? record;
    for (final _ShareRecord r in data.grants) {
      if (r.id == grantId) {
        record = r;
        break;
      }
    }
    if (record == null) {
      return false;
    }
    record.revoked = true;
    final File package = File('${_sharesDir.path}/${record.packageFile}');
    if (await package.exists()) {
      await package.delete();
    }
    await _save(data);
    return true;
  }

  /// The share link for [grant], when one can be produced from the
  /// record alone. Passcode shares have a stable link carrying the
  /// grant id; a token share's link is the credential itself, is
  /// shown once at creation, and cannot be reproduced from the
  /// stored hash — this returns null for those.
  Future<String?> linkFor(ShareGrant grant) async {
    final _ShareData data = await _load();
    for (final _ShareRecord r in data.grants) {
      if (r.id == grant.id) {
        return r.hasPasscode ? 'bitlock://share/${r.id}' : null;
      }
    }
    return null;
  }

  static String _hash(String credential) =>
      crypto.sha256.convert(utf8.encode(credential)).toString();

  static String _newToken() {
    final String encoded = base64UrlEncode(secureRandomBytes(32));
    return encoded.replaceAll('=', '');
  }

  static String _newShareId() => secureRandomBytes(16)
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();

  Future<_ShareData> _load() async {
    try {
      if (!await _recordsFile.exists()) {
        return _ShareData();
      }
      final Object? decoded = jsonDecode(await _recordsFile.readAsString());
      if (decoded is! Map<String, dynamic>) {
        return _ShareData();
      }
      final _ShareData data = _ShareData();
      final Object? grants = decoded['grants'];
      if (grants is List) {
        for (final Object? item in grants) {
          if (item is Map<String, dynamic>) {
            data.grants.add(_ShareRecord.fromJson(item));
          }
        }
      }
      final Object? received = decoded['received'];
      if (received is List) {
        for (final Object? item in received) {
          if (item is Map<String, dynamic>) {
            data.received.add(_ReceivedRecord.fromJson(item));
          }
        }
      }
      return data;
    } on Object {
      return _ShareData();
    }
  }

  Future<void> _save(_ShareData data) async {
    await _recordsFile.parent.create(recursive: true);
    final File temp = File('${_recordsFile.path}.tmp');
    await temp.writeAsString(
      jsonEncode(<String, Object>{
        'grants': data.grants.map((_ShareRecord r) => r.toJson()).toList(),
        'received':
            data.received.map((_ReceivedRecord r) => r.toJson()).toList(),
      }),
      flush: true,
    );
    await temp.rename(_recordsFile.path);
  }
}

/// The persisted share data: owner grants plus received records.
class _ShareData {
  final List<_ShareRecord> grants = <_ShareRecord>[];
  final List<_ReceivedRecord> received = <_ReceivedRecord>[];
}

/// One persisted owner grant. Holds no secrets and no file
/// metadata: the credential is present only as its SHA-256 hash,
/// and the shared file is referenced by its vault entry id
/// (DECISIONS #11).
class _ShareRecord {
  _ShareRecord({
    required this.id,
    required this.entryId,
    required this.createdAt,
    required this.expiresAt,
    required this.accessLimit,
    required this.accessCount,
    required this.permission,
    required this.hasPasscode,
    required this.revoked,
    required this.credentialHash,
    required this.packageFile,
  });

  factory _ShareRecord.fromJson(Map<String, dynamic> json) {
    return _ShareRecord(
      id: json['id'] as String,
      entryId: json['entryId'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      expiresAt: json['expiresAt'] == null
          ? null
          : DateTime.parse(json['expiresAt'] as String),
      accessLimit: json['accessLimit'] as int?,
      accessCount: json['accessCount'] as int? ?? 0,
      permission: SharePermission.values[(json['permission'] as int?) ?? 0],
      hasPasscode: json['hasPasscode'] as bool? ?? false,
      revoked: json['revoked'] as bool? ?? false,
      credentialHash: json['credentialHash'] as String,
      packageFile: json['packageFile'] as String,
    );
  }

  final String id;
  final String entryId;
  final DateTime createdAt;
  final DateTime? expiresAt;
  final int? accessLimit;
  int accessCount;
  final SharePermission permission;
  final bool hasPasscode;
  bool revoked;
  final String credentialHash;
  final String packageFile;

  /// The grant's lifecycle state at [now].
  ShareStatus statusAt(DateTime now) {
    if (revoked) {
      return ShareStatus.revoked;
    }
    final DateTime? expiry = expiresAt;
    if (expiry != null && !now.isBefore(expiry)) {
      return ShareStatus.expired;
    }
    final int? limit = accessLimit;
    if (limit != null && accessCount >= limit) {
      return ShareStatus.exhausted;
    }
    return ShareStatus.active;
  }

  /// This record as a display grant with its status at [now];
  /// the display name resolves through [namesById].
  ShareGrant toGrant(DateTime now, Map<String, String> namesById) {
    return ShareGrant(
      id: id,
      fileName: namesById[entryId] ?? 'File no longer in vault',
      createdAt: createdAt,
      expiresAt: expiresAt,
      status: statusAt(now),
      permission: permission,
      accessLimit: accessLimit,
      accessCount: accessCount,
      hasPasscode: hasPasscode,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'entryId': entryId,
        'createdAt': createdAt.toIso8601String(),
        'expiresAt': expiresAt?.toIso8601String(),
        'accessLimit': accessLimit,
        'accessCount': accessCount,
        'permission': permission.index,
        'hasPasscode': hasPasscode,
        'revoked': revoked,
        'credentialHash': credentialHash,
        'packageFile': packageFile,
      };
}

/// One persisted record of a file received through redemption.
/// References the imported vault entry by id, like the grants
/// (DECISIONS #11).
class _ReceivedRecord {
  _ReceivedRecord({
    required this.id,
    required this.entryId,
    required this.redeemedAt,
  });

  factory _ReceivedRecord.fromJson(Map<String, dynamic> json) {
    return _ReceivedRecord(
      id: json['id'] as String,
      entryId: json['entryId'] as String,
      redeemedAt: DateTime.parse(json['redeemedAt'] as String),
    );
  }

  final String id;
  final String entryId;
  final DateTime redeemedAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'entryId': entryId,
        'redeemedAt': redeemedAt.toIso8601String(),
      };
}
