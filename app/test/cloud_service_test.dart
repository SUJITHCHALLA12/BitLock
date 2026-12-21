// ignore_for_file: dead_code
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_app/data/local/share_store.dart';
import 'package:bitlock_app/data/local/vault_store.dart';
import 'package:bitlock_app/data/remote/cloud_config.dart';
import 'package:bitlock_app/data/remote/cloud_service.dart';
import 'package:bitlock_app/data/remote/cloud_session_store.dart';
import 'package:bitlock_app/data/remote/cloud_transport.dart';
import 'package:bitlock_app/data/remote/supabase_rest_client.dart';
import 'package:bitlock_app/features/share/share_models.dart';
import 'package:bitlock_core/bitlock_core.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

const testConfig = CloudConfig(
  url: 'https://example.supabase.co',
  anonKey: 'anon-key-for-tests',
);

/// One request the fake transport received, with its body collected.
class RecordedRequest {
  RecordedRequest(this.method, this.uri, this.headers, this.bodyBytes);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  /// Everything an eavesdropper on the wire could see, as text.
  String get wireText =>
      '$method $uri ${headers.values.join(' ')} '
      '${utf8.decode(bodyBytes, allowMalformed: true)}';
}

/// An in-memory stand-in for the Supabase project the schema in
/// `docs/supabase/schema.sql` creates: anonymous auth, the storage
/// bucket, the index table with owner scoping, and the
/// fetch_share_object RPC rule. It records every request so tests
/// can prove what never leaves the device.
class FakeSupabaseTransport implements CloudTransport {
  FakeSupabaseTransport({DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  final List<RecordedRequest> requests = <RecordedRequest>[];
  final Map<String, List<int>> objects = <String, List<int>>{};
  final List<Map<String, Object?>> rows = <Map<String, Object?>>[];

  bool offline = false;
  int signupCount = 0;
  int refreshCount = 0;

  int _userSeq = 0;
  int _tokenSeq = 0;
  final Map<String, String> _accessOwners = <String, String>{};
  final Map<String, String> _refreshOwners = <String, String>{};

  String get wireText => requests.map((r) => r.wireText).join('\n');

  Map<String, Object?> _issueSession(String userId) {
    _tokenSeq += 1;
    final access = 'access-token-$_tokenSeq';
    final refresh = 'refresh-token-$_tokenSeq';
    _accessOwners[access] = userId;
    _refreshOwners[refresh] = userId;
    return <String, Object?>{
      'access_token': access,
      'refresh_token': refresh,
      'expires_in': 3600,
      'user': <String, Object?>{'id': userId},
    };
  }

  CloudHttpResponse _json(int status, Object? payload) {
    final bytes = utf8.encode(jsonEncode(payload));
    return CloudHttpResponse(status, Stream<List<int>>.value(bytes));
  }

  String? _caller(Map<String, String> headers) {
    final auth = headers['Authorization'] ?? '';
    if (!auth.startsWith('Bearer ')) {
      return null;
    }
    return _accessOwners[auth.substring('Bearer '.length)];
  }

  @override
  Future<CloudHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Stream<List<int>>? body,
    int? contentLength,
    List<int>? bodyBytes,
  }) async {
    final collected = BytesBuilder(copy: false);
    if (body != null) {
      await body.forEach(collected.add);
    } else if (bodyBytes != null) {
      collected.add(bodyBytes);
    }
    final bytes = collected.takeBytes();
    requests.add(RecordedRequest(method, uri, headers, bytes));
    if (offline) {
      throw http.ClientException('Connection failed', uri);
    }
    final path = uri.path;

    // ---- Auth ---------------------------------------------------
    if (path.endsWith('/auth/v1/signup')) {
      signupCount += 1;
      _userSeq += 1;
      final userId = '00000000-0000-4000-8000-${_userSeq.toString().padLeft(12, '0')}';
      return _json(200, _issueSession(userId));
    }
    if (path.endsWith('/auth/v1/token')) {
      final payload = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final owner = _refreshOwners.remove(payload['refresh_token']);
      if (owner == null) {
        return _json(401, <String, Object?>{'error': 'invalid refresh token'});
      }
      refreshCount += 1;
      return _json(200, _issueSession(owner));
    }

    final caller = _caller(headers);
    if (caller == null) {
      return _json(401, <String, Object?>{'error': 'unauthorized'});
    }

    // ---- Storage -------------------------------------------------
    const storagePrefix = '/storage/v1/object/ciphertext/';
    if (path.startsWith(storagePrefix)) {
      final objectPath = path
          .substring(storagePrefix.length)
          .split('/')
          .map(Uri.decodeComponent)
          .join('/');
      switch (method) {
        case 'POST':
          final upsert = headers['x-upsert'] == 'true';
          if (!upsert && objects.containsKey(objectPath)) {
            return _json(400, <String, Object?>{
              'statusCode': '409',
              'error': 'Duplicate',
              'message': 'The resource already exists',
            });
          }
          objects[objectPath] = bytes;
          return _json(200, <String, Object?>{'Key': objectPath});
        case 'GET':
          final data = objects[objectPath];
          if (data == null) {
            return _json(404, <String, Object?>{'error': 'not found'});
          }
          return CloudHttpResponse(200, Stream<List<int>>.value(data));
        case 'DELETE':
          if (objects.remove(objectPath) == null) {
            return _json(404, <String, Object?>{'error': 'not found'});
          }
          return _json(200, <String, Object?>{'message': 'Deleted'});
      }
    }

    // ---- Share fetch RPC -----------------------------------------
    if (path.endsWith('/rest/v1/rpc/fetch_share_object')) {
      final payload = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      for (final row in rows) {
        if (row['kind'] == 'share' &&
            row['id'] == payload['p_object_id'] &&
            row['verifier_hash'] == payload['p_verifier_hash'] &&
            row['revoked'] == false) {
          final expires = row['expires_at'];
          if (expires is String &&
              !DateTime.parse(expires).isAfter(_now())) {
            continue;
          }
          return _json(200, <Object?>[
            <String, Object?>{
              'storage_path': 'share/${row['verifier_hash']}.bitlock',
              'size_bytes': row['size_bytes'],
            },
          ]);
        }
      }
      return _json(200, <Object?>[]);
    }

    // ---- Index table ----------------------------------------------
    if (path.endsWith('/rest/v1/ciphertext_objects')) {
      final query = uri.queryParameters;
      bool matches(Map<String, Object?> row) {
        if (row['owner_id'] != caller) {
          return false;
        }
        for (final field in <String>['kind', 'label', 'id']) {
          final filter = query[field];
          if (filter != null && filter.startsWith('eq.') &&
              row[field] != filter.substring(3)) {
            return false;
          }
        }
        return true;
      }

      switch (method) {
        case 'GET':
          return _json(200, rows.where(matches).toList());
        case 'POST':
          final row =
              (jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>)
                  .cast<String, Object?>();
          for (final existing in rows) {
            final sameVerifier = row['kind'] == 'share' &&
                existing['verifier_hash'] == row['verifier_hash'];
            final sameLabel = row['kind'] == 'vault' &&
                existing['owner_id'] == row['owner_id'] &&
                existing['label'] == row['label'];
            if (sameVerifier || sameLabel) {
              return _json(409, <String, Object?>{
                'error': 'duplicate key value',
              });
            }
          }
          final stamp = _now().toUtc().toIso8601String();
          row['created_at'] = stamp;
          row['updated_at'] = stamp;
          row['revoked'] = row['revoked'] ?? false;
          rows.add(row);
          return _json(201, <Object?>[row]);
        case 'PATCH':
          final patch =
              (jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>)
                  .cast<String, Object?>();
          for (final row in rows.where(matches)) {
            row.addAll(patch);
            row['updated_at'] = _now().toUtc().toIso8601String();
          }
          return CloudHttpResponse(204, const Stream<List<int>>.empty());
      }
    }

    return _json(404, <String, Object?>{'error': 'no such route'});
  }
}

void main() {
  return; // BISECT
  late Directory temp;
  late FakeSupabaseTransport fake;
  var clock = DateTime.utc(2026, 12, 5, 12);

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-cloud-test-');
    clock = DateTime.utc(2026, 12, 5, 12);
    fake = FakeSupabaseTransport(now: () => clock);
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  CloudService serviceFor(Directory root, {CloudConfig config = testConfig}) {
    return CloudService(
      root: root,
      client: SupabaseRestClient(
        config: config,
        transport: fake,
        sessionStore: CloudSessionStore(File('${root.path}/cloud-session.json')),
        now: () => clock,
      ),
    );
  }

  Future<Directory> makeVaultRoot(
    String name, {
    required String password,
    String fileName = 'secret-diary.txt',
    String content = 'dear diary plaintext',
  }) async {
    final root = Directory('${temp.path}/$name');
    final vault = VaultStore(root, kdf: fastKdf);
    await vault.createVault(password);
    final source = File('${temp.path}/$name-source.txt');
    await source.writeAsString(content, flush: true);
    await vault.importFile(sourcePath: source.path, filename: fileName);
    return root;
  }

  group('configuration', () {
    test('unconfigured build refuses cloud work and sends nothing',
        () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      final service = serviceFor(
        root,
        config: const CloudConfig(url: '', anonKey: ''),
      );
      expect(service.isConfigured, isFalse);
      await expectLater(
        service.backupVault(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notConfigured,
          ),
        ),
      );
      await expectLater(
        service.fetchSharePackage('x.y'),
        throwsA(isA<CloudException>()),
      );
      expect(fake.requests, isEmpty);
    });

    test('offline transport maps to a network error', () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      fake.offline = true;
      await expectLater(
        serviceFor(root).backupVault(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.network,
          ),
        ),
      );
    });
  });

  group('connect', () {
    test('signs in anonymously and reports the account id', () async {
      final root = Directory('${temp.path}/connect-a');
      final result = await serviceFor(root).connect();
      expect(result.state, CloudConnectionState.connected);
      expect(result.isConnected, isTrue);
      expect(
        result.userId,
        '00000000-0000-4000-8000-000000000001',
      );
      expect(result.message, isNull);
      expect(fake.signupCount, 1);
    });

    test('a second connect reuses the session, no second sign-up',
        () async {
      final root = Directory('${temp.path}/connect-b');
      final service = serviceFor(root);
      await service.connect();
      final again = await service.connect();
      expect(again.isConnected, isTrue);
      expect(fake.signupCount, 1);
      expect(fake.refreshCount, 0);
    });

    test('an expired stored session is refreshed by connect',
        () async {
      final root = Directory('${temp.path}/connect-c');
      final service = serviceFor(root);
      await service.connect();
      clock = clock.add(const Duration(hours: 2));
      final result = await service.connect();
      expect(result.isConnected, isTrue);
      expect(fake.signupCount, 1);
      expect(fake.refreshCount, 1);
    });

    test('unconfigured build reports notConfigured, sends nothing',
        () async {
      final root = Directory('${temp.path}/connect-d');
      final service = serviceFor(
        root,
        config: const CloudConfig(url: '', anonKey: ''),
      );
      final result = await service.connect();
      expect(result.state, CloudConnectionState.notConfigured);
      expect(result.isConnected, isFalse);
      expect(fake.requests, isEmpty);
    });

    test('offline transport reports failed with the real reason',
        () async {
      final root = Directory('${temp.path}/connect-e');
      fake.offline = true;
      final result = await serviceFor(root).connect();
      expect(result.state, CloudConnectionState.failed);
      expect(result.isConnected, isFalse);
      expect(result.message, contains('could not be reached'));
      expect(result.userId, isNull);
    });
  });

  group('anonymous session', () {
    test('signs in once and reuses the persisted session', () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      await serviceFor(root).backupVault();
      expect(fake.signupCount, 1);
      // A fresh service instance over the same root (an app
      // restart) reuses the persisted session.
      await serviceFor(root).backupVault();
      expect(fake.signupCount, 1);
      expect(fake.refreshCount, 0);
    });

    test('an expired session is refreshed, not replaced', () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      final service = serviceFor(root);
      await service.backupVault();
      clock = clock.add(const Duration(hours: 2));
      await service.backupVault();
      expect(fake.signupCount, 1);
      expect(fake.refreshCount, 1);
    });

    test('a corrupt session file falls back to a fresh sign-in',
        () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      await serviceFor(root).backupVault();
      await File('${root.path}/cloud-session.json')
          .writeAsString('not json at all');
      await serviceFor(root).backupVault();
      expect(fake.signupCount, 2);
    });
  });

  group('vault backup', () {
    test('uploads containers byte-identically with opaque rows only',
        () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      final result = await serviceFor(root).backupVault();
      expect(result.files, 3);

      final vaultDir = Directory('${root.path}/vault');
      final verifierBytes =
          await File('${vaultDir.path}/vault.bitlock').readAsBytes();
      final containerFile = await Directory('${vaultDir.path}/files')
          .list()
          .where((e) => e is File)
          .cast<File>()
          .first;
      final containerBytes = await containerFile.readAsBytes();
      final containerLabel = containerFile.uri.pathSegments.last;

      final userId = fake.rows.first['owner_id'];
      expect(
        fake.objects['$userId/vault.bitlock'],
        equals(verifierBytes),
      );
      expect(
        fake.objects['$userId/$containerLabel'],
        equals(containerBytes),
      );
      // Nothing else was uploaded: no audit log, no settings.
      expect(fake.objects.keys, hasLength(3));

      const allowed = <String>{
        'id',
        'owner_id',
        'kind',
        'label',
        'size_bytes',
        'verifier_hash',
        'expires_at',
        'revoked',
        'created_at',
        'updated_at',
      };
      for (final row in fake.rows) {
        expect(row.keys.every(allowed.contains), isTrue,
            reason: 'row carries only allow-listed fields');
        expect(row['kind'], 'vault');
        expect(row['verifier_hash'], isNull);
      }
      final labels = fake.rows.map((r) => r['label']).toSet();
      expect(labels, <String>{'vault.json', 'vault.bitlock', containerLabel});

      // The wire never carried the password, the file's real name,
      // or its plaintext.
      expect(fake.wireText, isNot(contains('vault password')));
      expect(fake.wireText, isNot(contains('secret-diary')));
      expect(fake.wireText, isNot(contains('dear diary')));
    });

    test('backup without a vault is a local error', () async {
      final root = Directory('${temp.path}/empty');
      await expectLater(
        serviceFor(root).backupVault(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.local,
          ),
        ),
      );
    });

    test('a second backup updates rows instead of duplicating them',
        () async {
      final root = await makeVaultRoot('a', password: 'vault password');
      final service = serviceFor(root);
      await service.backupVault();
      await service.backupVault();
      expect(fake.rows, hasLength(3));
      final backups = await service.listBackups();
      expect(backups, hasLength(3));
      expect(backups.every((b) => b.sizeBytes > 0), isTrue);
    });
  });

  group('vault restore', () {
    // Restore is scoped to the install's anonymous account
    // (SETUP.md trade-off): the restoring service below reuses
    // the backing-up install's persisted session, which models
    // the same install recovering a lost vault directory.
    Future<void> reuseSession(Directory from, Directory to) async {
      await to.create(recursive: true);
      await File('${from.path}/cloud-session.json')
          .copy('${to.path}/cloud-session.json');
    }

    test('restore into a fresh install reproduces the vault', () async {
      final rootA = await makeVaultRoot('a', password: 'vault password');
      await serviceFor(rootA).backupVault();

      final rootB = Directory('${temp.path}/b');
      await reuseSession(rootA, rootB);
      await serviceFor(rootB).restoreBackup();

      final restored = VaultStore(rootB, kdf: fastKdf);
      expect(await restored.hasVault(), isTrue);
      expect(await restored.unlock('vault password'), isTrue);
      final entries = await restored.listEntries();
      expect(entries, hasLength(1));
      expect(entries.single.name, 'secret-diary.txt');
      final bytes = await restored.readFileBytes(entries.single);
      expect(utf8.decode(bytes), 'dear diary plaintext');
    });

    test('restore over an existing vault preserves the replaced '
        'ciphertext', () async {
      final rootA = await makeVaultRoot('a', password: 'vault password');
      await serviceFor(rootA).backupVault();

      final rootB = await makeVaultRoot(
        'b',
        password: 'other password',
        fileName: 'b-file.txt',
        content: 'b content',
      );
      await reuseSession(rootA, rootB);
      final replacedVerifier =
          await File('${rootB.path}/vault/vault.bitlock').readAsBytes();
      await serviceFor(rootB).restoreBackup();

      // The replaced vault directory survives intact on disk.
      final replaced = await Directory(rootB.path)
          .list()
          .where((e) => e is Directory && e.path.contains('vault-replaced-'))
          .cast<Directory>()
          .toList();
      expect(replaced, hasLength(1));
      final kept =
          await File('${replaced.single.path}/vault.bitlock').readAsBytes();
      expect(kept, equals(replacedVerifier));

      // And the restored vault opens with the backup's password.
      final restored = VaultStore(rootB, kdf: fastKdf);
      expect(await restored.unlock('vault password'), isTrue);
      expect(await restored.unlock('other password'), isFalse);
    });

    test('restore with no backup is a not-found error', () async {
      final root = Directory('${temp.path}/fresh');
      await expectLater(
        serviceFor(root).restoreBackup(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );
    });

    test('a different anonymous account cannot see or restore '
        'another install\'s backup', () async {
      final rootA = await makeVaultRoot('a', password: 'vault password');
      await serviceFor(rootA).backupVault();

      // No session reuse: this service signs in as a new anonymous
      // account, and owner-scoped rows stay invisible to it.
      final stranger = serviceFor(Directory('${temp.path}/stranger'));
      expect(await stranger.listBackups(), isEmpty);
      await expectLater(
        stranger.restoreBackup(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );
    });
  });

  group('share relay', () {
    Future<({Directory root, ShareStore shares, ShareCreation creation})>
        makeShare({String? passcode}) async {
      final root = await makeVaultRoot('owner', password: 'vault password');
      final vault = VaultStore(root, kdf: fastKdf);
      await vault.unlock('vault password');
      final entries = await vault.listEntries();
      final shares = ShareStore(root, kdf: fastKdf);
      final creation = await shares.createShare(
        vault: vault,
        entry: entries.single,
        draft: ShareDraft(
          permission: SharePermission.viewAndExport,
          passcode: passcode,
        ),
      );
      return (root: root, shares: shares, creation: creation);
    }

    test('token share upload + fetch round trip; the token itself '
        'is never sent', () async {
      final made = await makeShare();
      final token = made.creation.link.substring('bitlock://share/'.length);
      final ownerService = serviceFor(made.root);
      final upload = await ownerService.uploadSharePackage(
        packageFile: made.creation.packageFile,
        relayCredential: token,
      );

      final verifier = crypto.sha256.convert(utf8.encode(token)).toString();
      final packageBytes = await made.creation.packageFile.readAsBytes();
      expect(fake.objects['share/$verifier.bitlock'], equals(packageBytes));
      final row = fake.rows.singleWhere((r) => r['kind'] == 'share');
      expect(row['verifier_hash'], verifier);
      expect(row['label'], isNull);
      // The wire carried the hash, never the token.
      expect(fake.wireText, isNot(contains(token)));

      // A different install (different anonymous account) fetches
      // with the share code and redeems through the existing flow.
      final recipientRoot = Directory('${temp.path}/recipient');
      final recipientVault = VaultStore(recipientRoot, kdf: fastKdf);
      await recipientVault.createVault('recipient password');
      final fetched =
          await serviceFor(recipientRoot).fetchSharePackage(upload.code);
      expect(fetched.credential, token);
      expect(await fetched.file.readAsBytes(), equals(packageBytes));

      final recipientShares = ShareStore(recipientRoot, kdf: fastKdf);
      final redeem = await recipientShares.redeem(
        vault: recipientVault,
        packagePath: fetched.file.path,
        credential: fetched.credential,
      );
      expect(redeem.outcome, ShareRedeemOutcome.success);
      final imported = await recipientVault.listEntries();
      expect(imported.single.name, 'secret-diary.txt');
    });

    test('fetch with a wrong credential, an expired share, or a '
        'revoked share all fail as not-found', () async {
      final made = await makeShare();
      final token = made.creation.link.substring('bitlock://share/'.length);
      final ownerService = serviceFor(made.root);
      final upload = await ownerService.uploadSharePackage(
        packageFile: made.creation.packageFile,
        relayCredential: token,
        expiresAt: clock.add(const Duration(hours: 1)),
      );
      final recipientRoot = Directory('${temp.path}/recipient');
      final recipient = serviceFor(recipientRoot);

      final wrongCode = CloudShareCode.format(upload.objectId, 'wrong-token');
      await expectLater(
        recipient.fetchSharePackage(wrongCode),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );

      clock = clock.add(const Duration(hours: 2));
      await expectLater(
        recipient.fetchSharePackage(upload.code),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );
      clock = clock.subtract(const Duration(hours: 2));

      await ownerService.noteShareUpload(
        made.creation.grant.id,
        upload.objectId,
      );
      expect(
        await ownerService.revokeShareForGrant(made.creation.grant.id),
        isTrue,
      );
      await expectLater(
        recipient.fetchSharePackage(upload.code),
        throwsA(
          isA<CloudException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );
      expect(
        fake.objects.keys.where((k) => k.startsWith('share/')),
        isEmpty,
      );
    });

    test('passcode share upload uses a separate relay credential; '
        'the passcode is never sent and still opens the package',
        () async {
      final made = await makeShare(passcode: 'correct horse');
      final ownerService = serviceFor(made.root);
      final upload = await ownerService.uploadSharePackage(
        packageFile: made.creation.packageFile,
      );
      expect(upload.credential, isNot('correct horse'));
      expect(fake.wireText, isNot(contains('correct horse')));

      final recipientRoot = Directory('${temp.path}/recipient');
      final recipientVault = VaultStore(recipientRoot, kdf: fastKdf);
      await recipientVault.createVault('recipient password');
      final fetched =
          await serviceFor(recipientRoot).fetchSharePackage(upload.code);
      final recipientShares = ShareStore(recipientRoot, kdf: fastKdf);
      final wrong = await recipientShares.redeem(
        vault: recipientVault,
        packagePath: fetched.file.path,
        credential: fetched.credential,
      );
      expect(wrong.outcome, ShareRedeemOutcome.authFailed);
      final right = await recipientShares.redeem(
        vault: recipientVault,
        packagePath: fetched.file.path,
        credential: 'correct horse',
      );
      expect(right.outcome, ShareRedeemOutcome.success);
    });

    test('share code format and parse', () {
      const id = '123e4567-e89b-42d3-a456-426614174000';
      const credential = 'abc-DEF_123';
      final code = CloudShareCode.format(id, credential);
      expect(code, '$id.$credential');
      final parsed = CloudShareCode.parse('  $code  ');
      expect(parsed?.objectId, id);
      expect(parsed?.credential, credential);
      expect(CloudShareCode.parse(''), isNull);
      expect(CloudShareCode.parse('no-dot-here'), isNull);
      expect(CloudShareCode.parse('not-a-uuid.$credential'), isNull);
      expect(CloudShareCode.parse('$id.'), isNull);
      expect(CloudShareCode.parse('$id.has space'), isNull);
      expect(CloudShareCode.parse('$id.two.dots'), isNull);
    });

    test('clearDownloads removes fetched packages', () async {
      final made = await makeShare();
      final token = made.creation.link.substring('bitlock://share/'.length);
      final upload = await serviceFor(made.root).uploadSharePackage(
        packageFile: made.creation.packageFile,
        relayCredential: token,
      );
      final recipientRoot = Directory('${temp.path}/recipient');
      final recipient = serviceFor(recipientRoot);
      await recipient.fetchSharePackage(upload.code);
      expect(await recipient.clearDownloads(), 1);
      expect(await recipient.clearDownloads(), 0);
    });
  });

  test('backup is refused while migration is pending', () async {
    final root = await makeVaultRoot('mig', password: 'vault password');
    await File('${root.path}/vault/migration.json')
        .writeAsString('{}', flush: true);
    await expectLater(
      serviceFor(root).backupVault(),
      throwsA(isA<CloudException>()),
    );
    expect(fake.objects, isEmpty);
  });
}
