import 'dart:convert';
import 'dart:io';

import 'cloud_config.dart';
import 'cloud_session_store.dart';
import 'cloud_transport.dart';

/// One row of the `ciphertext_objects` index table, as the app
/// uses it. Mirrors `docs/supabase/schema.sql`: opaque ids, sizes,
/// and timestamps — the row never carries a file name, a password,
/// or key material (vault rows reference containers by their
/// on-disk name, itself an opaque random id per DECISIONS #11).
class CloudObjectRow {
  /// Creates a row.
  const CloudObjectRow({
    required this.id,
    required this.ownerId,
    required this.kind,
    required this.sizeBytes,
    required this.revoked,
    required this.createdAt,
    required this.updatedAt,
    this.label,
    this.verifierHash,
    this.expiresAt,
  });

  /// Decodes a row from a PostgREST JSON object.
  factory CloudObjectRow.fromJson(Map<String, dynamic> json) {
    return CloudObjectRow(
      id: json['id'] as String,
      ownerId: json['owner_id'] as String,
      kind: json['kind'] as String,
      label: json['label'] as String?,
      sizeBytes: (json['size_bytes'] as num).toInt(),
      verifierHash: json['verifier_hash'] as String?,
      expiresAt: json['expires_at'] == null
          ? null
          : DateTime.parse(json['expires_at'] as String),
      revoked: json['revoked'] as bool? ?? false,
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
    );
  }

  /// Object id (UUID) — also the id half of a share code.
  final String id;

  /// Owning anonymous account's user id.
  final String ownerId;

  /// `vault` (a backup container) or `share` (a share package).
  final String kind;

  /// Vault rows only: the local container file name (opaque).
  final String? label;

  /// Ciphertext size in bytes.
  final int sizeBytes;

  /// Share rows only: SHA-256 hex of the relay credential.
  final String? verifierHash;

  /// Share rows only: when the share stops being fetchable.
  final DateTime? expiresAt;

  /// Share rows only: whether the owner revoked the share.
  final bool revoked;

  /// Row creation time (server clock).
  final DateTime createdAt;

  /// Row last-update time (server clock).
  final DateTime updatedAt;
}

/// What the share-fetch RPC returns for a fetchable share: where
/// the ciphertext lives and how large it is. Never the credential
/// and never plaintext.
class ShareObjectRef {
  /// Creates a share object reference.
  const ShareObjectRef({required this.storagePath, required this.sizeBytes});

  /// Path inside the `ciphertext` bucket.
  final String storagePath;

  /// Ciphertext size in bytes.
  final int sizeBytes;
}

/// The Supabase REST surface BitLock uses: anonymous auth, storage
/// objects, the index table, and the share-fetch RPC.
///
/// Written against plain REST (DECISIONS #16) so every request the
/// app can make is visible in this one file — the zero-knowledge
/// claim depends on that auditability. All methods throw
/// [CloudException] with secret-free messages on failure.
class SupabaseRestClient {
  /// Creates a client. [now] is injectable for session-expiry
  /// tests and defaults to the wall clock.
  SupabaseRestClient({
    required this.config,
    required this.transport,
    required this.sessionStore,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Build-time configuration (project URL + anon key).
  final CloudConfig config;

  /// HTTP transport (fakeable in tests).
  final CloudTransport transport;

  /// Where the anonymous session persists.
  final CloudSessionStore sessionStore;

  final DateTime Function() _now;

  CloudSession? _session;

  static const String _bucket = 'ciphertext';
  static const String _table = 'ciphertext_objects';
  static const String _select =
      'id,owner_id,kind,label,size_bytes,verifier_hash,expires_at,'
      'revoked,created_at,updated_at';

  /// The current session's anonymous user id, signing in if
  /// needed. Backup storage paths are built from this id.
  Future<String> currentUserId() async => (await ensureSession()).userId;

  /// Returns a valid session: the persisted one when it is fresh,
  /// a refreshed one when it lapsed, or a fresh anonymous sign-in
  /// when there is none (or the stored account no longer exists).
  Future<CloudSession> ensureSession() async {
    _requireConfigured();
    var session = _session ??= await sessionStore.load();
    if (session != null && !session.isExpired(_now())) {
      return session;
    }
    if (session != null) {
      try {
        session = await _refresh(session);
        _session = session;
        await sessionStore.save(session);
        return session;
      } on CloudException catch (e) {
        if (e.kind != CloudErrorKind.unauthorized) {
          rethrow;
        }
        // The anonymous account is gone (project reset, user
        // deleted): fall through to a fresh sign-in. The old
        // backups stay tied to the old account — the documented
        // trade-off of anonymous auth (SETUP.md step 2).
        _session = null;
      }
    }
    final fresh = await _signInAnonymously();
    _session = fresh;
    await sessionStore.save(fresh);
    return fresh;
  }

  /// Uploads [body] (exactly [length] bytes) to [path] in the
  /// bucket, streamed. With [upsert], an existing object is
  /// replaced (the owner's own backup objects); without it, an
  /// existing object is a [CloudErrorKind.conflict] (share
  /// objects are immutable).
  Future<void> uploadObject(
    String path,
    Stream<List<int>> body,
    int length, {
    bool upsert = false,
  }) async {
    final response = await _send(
      'POST',
      _storageUri(path),
      headers: <String, String>{
        'Content-Type': 'application/octet-stream',
        'x-upsert': upsert.toString(),
      },
      body: body,
      contentLength: length,
      authenticated: true,
    );
    if (response.statusCode == 400) {
      // Storage reports an existing object (without upsert) as a
      // 400 "already exists" rather than a 409; map it to the
      // conflict kind the share-relay logic expects.
      final text = await response.readText();
      if (text.contains('already exists') || text.contains('Duplicate')) {
        throw const CloudException(
          CloudErrorKind.conflict,
          'That cloud object already exists.',
        );
      }
      throw const CloudException(
        CloudErrorKind.server,
        'The cloud service failed the upload (HTTP 400).',
      );
    }
    await _expectOk(response, const <int>{200}, 'upload');
  }

  /// Downloads the object at [path] to [dest], streamed through a
  /// `.part` file that is renamed into place only on success — a
  /// failed download leaves nothing at [dest].
  Future<void> downloadObject(String path, File dest) async {
    final response = await _send(
      'GET',
      _storageUri(path),
      authenticated: true,
    );
    if (response.statusCode == 404) {
      throw const CloudException(
        CloudErrorKind.notFound,
        'That cloud object no longer exists.',
      );
    }
    if (response.statusCode != 200) {
      await response.readBytes();
      throw CloudException(
        CloudErrorKind.server,
        'Download failed (HTTP ${response.statusCode}).',
      );
    }
    await dest.parent.create(recursive: true);
    final part = File('${dest.path}.part');
    final sink = part.openWrite();
    try {
      await sink.addStream(response.body);
      await sink.flush();
      await sink.close();
    } on Object {
      await sink.close();
      if (await part.exists()) {
        await part.delete();
      }
      throw const CloudException(
        CloudErrorKind.network,
        'The download was interrupted.',
      );
    }
    await part.rename(dest.path);
  }

  /// Deletes the object at [path]. Returns false when it was
  /// already gone — deletion is idempotent cleanup.
  Future<bool> deleteObject(String path) async {
    final response = await _send(
      'DELETE',
      _storageUri(path),
      authenticated: true,
    );
    if (response.statusCode == 404) {
      return false;
    }
    await _expectOk(response, const <int>{200, 204}, 'delete');
    return true;
  }

  /// Lists this account's index rows of [kind] (`vault` or
  /// `share`), newest first. RLS scopes the result to the caller;
  /// the explicit owner filter keeps the intent obvious.
  Future<List<CloudObjectRow>> listObjects({required String kind}) async {
    final session = await ensureSession();
    final uri = _restUri(_table, <String, String>{
      'select': _select,
      'kind': 'eq.$kind',
      'owner_id': 'eq.${session.userId}',
      'order': 'created_at.desc',
    });
    final response = await _send('GET', uri, authenticated: true);
    final json = await _expectJson(response, 'list');
    if (json is! List) {
      throw const CloudException(
        CloudErrorKind.server,
        'The cloud service answered unexpectedly.',
      );
    }
    return json
        .whereType<Map<String, dynamic>>()
        .map(CloudObjectRow.fromJson)
        .toList(growable: false);
  }

  /// Inserts one index row and returns it as stored.
  Future<CloudObjectRow> insertObject({
    required String id,
    required String kind,
    required int sizeBytes,
    String? label,
    String? verifierHash,
    DateTime? expiresAt,
  }) async {
    final session = await ensureSession();
    final payload = <String, Object?>{
      'id': id,
      'owner_id': session.userId,
      'kind': kind,
      'label': label,
      'size_bytes': sizeBytes,
      'verifier_hash': verifierHash,
      'expires_at': expiresAt?.toUtc().toIso8601String(),
    };
    final response = await _send(
      'POST',
      _restUri(_table, const <String, String>{}),
      headers: const <String, String>{
        'Content-Type': 'application/json',
        'Prefer': 'return=representation',
      },
      bodyBytes: utf8.encode(jsonEncode(payload)),
      authenticated: true,
    );
    if (response.statusCode == 409) {
      await response.readBytes();
      throw const CloudException(
        CloudErrorKind.conflict,
        'That cloud object is already recorded.',
      );
    }
    final json = await _expectJson(response, 'record');
    if (json is List && json.isNotEmpty && json.first is Map<String, dynamic>) {
      return CloudObjectRow.fromJson(json.first as Map<String, dynamic>);
    }
    throw const CloudException(
      CloudErrorKind.server,
      'The cloud service answered unexpectedly.',
    );
  }

  /// Updates fields of one of this account's index rows.
  Future<void> updateObject(String id, Map<String, Object?> fields) async {
    final uri = _restUri(_table, <String, String>{'id': 'eq.$id'});
    final response = await _send(
      'PATCH',
      uri,
      headers: const <String, String>{'Content-Type': 'application/json'},
      bodyBytes: utf8.encode(jsonEncode(fields)),
      authenticated: true,
    );
    await _expectOk(response, const <int>{200, 204}, 'update');
  }

  /// Asks the share-fetch RPC about [objectId] + [verifierHash].
  /// Returns null when the share is unknown, revoked, or expired —
  /// the RPC deliberately does not distinguish those cases.
  Future<ShareObjectRef?> fetchShareObject(
    String objectId,
    String verifierHash,
  ) async {
    final response = await _send(
      'POST',
      _restUri('rpc/fetch_share_object', const <String, String>{}),
      headers: const <String, String>{'Content-Type': 'application/json'},
      bodyBytes: utf8.encode(
        jsonEncode(<String, Object>{
          'p_object_id': objectId,
          'p_verifier_hash': verifierHash,
        }),
      ),
      authenticated: true,
    );
    final json = await _expectJson(response, 'fetch');
    if (json is List) {
      if (json.isEmpty) {
        return null;
      }
      final row = json.first;
      if (row is Map<String, dynamic>) {
        return ShareObjectRef(
          storagePath: row['storage_path'] as String,
          sizeBytes: (row['size_bytes'] as num).toInt(),
        );
      }
    }
    throw const CloudException(
      CloudErrorKind.server,
      'The cloud service answered unexpectedly.',
    );
  }

  // ------------------------------------------------------------------
  // Auth
  // ------------------------------------------------------------------

  Future<CloudSession> _signInAnonymously() async {
    final response = await _send(
      'POST',
      _authUri('signup'),
      headers: const <String, String>{'Content-Type': 'application/json'},
      bodyBytes: utf8.encode(jsonEncode(<String, Object>{'data': <String, Object>{}})),
      authenticated: false,
    );
    final json = await _expectJson(response, 'sign-in', authCall: true);
    return _parseSession(json);
  }

  Future<CloudSession> _refresh(CloudSession session) async {
    final uri = _authUri('token', <String, String>{
      'grant_type': 'refresh_token',
    });
    final response = await _send(
      'POST',
      uri,
      headers: const <String, String>{'Content-Type': 'application/json'},
      bodyBytes: utf8.encode(
        jsonEncode(<String, Object>{'refresh_token': session.refreshToken}),
      ),
      authenticated: false,
    );
    final json = await _expectJson(response, 'session refresh', authCall: true);
    return _parseSession(json);
  }

  CloudSession _parseSession(Object? json) {
    if (json is Map<String, dynamic>) {
      final access = json['access_token'];
      final refresh = json['refresh_token'];
      final expiresIn = json['expires_in'];
      final user = json['user'];
      if (access is String &&
          refresh is String &&
          expiresIn is num &&
          user is Map<String, dynamic> &&
          user['id'] is String) {
        return CloudSession(
          userId: user['id'] as String,
          accessToken: access,
          refreshToken: refresh,
          expiresAt: _now().add(Duration(seconds: expiresIn.toInt())),
        );
      }
    }
    throw const CloudException(
      CloudErrorKind.server,
      'The cloud service answered unexpectedly.',
    );
  }

  // ------------------------------------------------------------------
  // Plumbing
  // ------------------------------------------------------------------

  void _requireConfigured() {
    if (!config.isConfigured) {
      throw const CloudException(
        CloudErrorKind.notConfigured,
        'Cloud is not configured in this build.',
      );
    }
  }

  Uri _authUri(String path, [Map<String, String>? query]) {
    return config.baseUri.replace(
      path: '${config.baseUri.path}/auth/v1/$path',
      queryParameters: query,
    );
  }

  Uri _restUri(String path, Map<String, String> query) {
    return config.baseUri.replace(
      path: '${config.baseUri.path}/rest/v1/$path',
      queryParameters: query.isEmpty ? null : query,
    );
  }

  Uri _storageUri(String objectPath) {
    final encoded = objectPath.split('/').map(Uri.encodeComponent).join('/');
    return config.baseUri.replace(
      path: '${config.baseUri.path}/storage/v1/object/$_bucket/$encoded',
    );
  }

  Future<CloudHttpResponse> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Stream<List<int>>? body,
    int? contentLength,
    List<int>? bodyBytes,
    required bool authenticated,
  }) async {
    _requireConfigured();
    final allHeaders = <String, String>{'apikey': config.anonKey};
    if (authenticated) {
      final session = await ensureSession();
      allHeaders['Authorization'] = 'Bearer ${session.accessToken}';
    }
    allHeaders.addAll(headers);
    try {
      return await transport.send(
        method,
        uri,
        headers: allHeaders,
        body: body,
        contentLength: contentLength,
        bodyBytes: bodyBytes,
      );
    } on CloudException {
      rethrow;
    } on Object {
      throw const CloudException(
        CloudErrorKind.network,
        'The cloud service could not be reached.',
      );
    }
  }

  Future<void> _expectOk(
    CloudHttpResponse response,
    Set<int> okStatuses,
    String what,
  ) async {
    if (okStatuses.contains(response.statusCode)) {
      await response.readBytes();
      return;
    }
    await response.readBytes();
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw CloudException(
        CloudErrorKind.unauthorized,
        'The cloud session was refused during $what.',
      );
    }
    if (response.statusCode == 404) {
      throw CloudException(
        CloudErrorKind.notFound,
        'That cloud object no longer exists.',
      );
    }
    if (response.statusCode == 409) {
      throw CloudException(
        CloudErrorKind.conflict,
        'That cloud object already exists.',
      );
    }
    throw CloudException(
      CloudErrorKind.server,
      'The cloud service failed the $what (HTTP ${response.statusCode}).',
    );
  }

  Future<Object?> _expectJson(
    CloudHttpResponse response,
    String what, {
    bool authCall = false,
  }) async {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        return await response.readJson();
      } on FormatException {
        throw const CloudException(
          CloudErrorKind.server,
          'The cloud service answered unexpectedly.',
        );
      }
    }
    await response.readBytes();
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw CloudException(
        CloudErrorKind.unauthorized,
        authCall
            ? 'Anonymous sign-in was refused. It may not be enabled '
                'on the cloud project.'
            : 'The cloud session was refused during $what.',
      );
    }
    if (response.statusCode == 409) {
      throw CloudException(
        CloudErrorKind.conflict,
        'That cloud object is already recorded.',
      );
    }
    throw CloudException(
      CloudErrorKind.server,
      'The cloud service failed the $what (HTTP ${response.statusCode}).',
    );
  }
}
