import 'dart:io';

import 'package:bitlock_app/data/local/biometric_service.dart';
import 'package:bitlock_app/data/local/vault_store.dart';
import 'package:bitlock_core/bitlock_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

/// Builds a legacy v1 vault on disk exactly as the pre-v2 app did:
/// a password verifier container plus password containers in
/// `vault/files/`, no manifest.
Future<void> buildLegacyVault(
  Directory root,
  String password,
  Map<String, List<int>> files,
) async {
  final vaultDir = Directory('${root.path}/vault');
  final filesDir = Directory('${vaultDir.path}/files');
  await filesDir.create(recursive: true);
  final seed = File('${vaultDir.path}/.seed');
  await seed.writeAsBytes('bitlock-vault-v1'.codeUnits, flush: true);
  await encryptFile(
    seed.path,
    '${vaultDir.path}/vault.bitlock',
    password,
    kdf: fastKdf,
    filename: 'vault.bitlock',
    mimeType: 'application/x-bitlock-vault',
  );
  await seed.delete();
  var i = 0;
  for (final entry in files.entries) {
    i++;
    final source = File('${root.path}/src-$i');
    await source.writeAsBytes(entry.value, flush: true);
    final id = i.toRadixString(16).padLeft(32, '0');
    await encryptFile(
      source.path,
      '${filesDir.path}/$id.bitlock',
      password,
      kdf: fastKdf,
      filename: entry.key,
    );
    await source.delete();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late Directory root;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-v2-app-test-');
    root = Directory('${temp.path}/app');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  test('legacy vault migrates on unlock and keeps every file', () async {
    await buildLegacyVault(root, 'pw', <String, List<int>>{
      'note.txt': 'hello vault'.codeUnits,
      'data.bin': List<int>.generate(70000, (i) => i % 251),
    });
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.unlock('wrong'), isFalse);
    expect(await store.unlock('pw'), isTrue);
    expect(await store.migrationPending, isFalse);
    expect(
      await File('${root.path}/vault/vault.json').exists(),
      isTrue,
    );
    // Every container is v2 now.
    expect(
      await containerVersion('${root.path}/vault/vault.bitlock'),
      2,
    );
    final entries = await store.listEntries();
    expect(entries, hasLength(2));
    final note = entries.firstWhere((e) => e.name == 'note.txt');
    expect(
      String.fromCharCodes(await store.readFileBytes(note)),
      'hello vault',
    );
    // A fresh store unlocks the migrated vault with the password,
    // and new imports are v2.
    store.lock();
    final reopened = VaultStore(root, kdf: fastKdf);
    expect(await reopened.unlock('pw'), isTrue);
    final source = File('${temp.path}/new.txt');
    await source.writeAsString('new file', flush: true);
    final added = await reopened.importFile(
      sourcePath: source.path,
      filename: 'new.txt',
    );
    expect(
      await containerVersion(
        '${root.path}/vault/files/${added.id}.bitlock',
      ),
      2,
    );
    expect(
      String.fromCharCodes(await reopened.readFileBytes(added)),
      'new file',
    );
  });

  test('migration is idempotent across repeated unlocks', () async {
    await buildLegacyVault(root, 'pw', <String, List<int>>{
      'a.txt': 'a'.codeUnits,
    });
    for (var i = 0; i < 3; i++) {
      final store = VaultStore(root, kdf: fastKdf);
      expect(await store.unlock('pw'), isTrue);
      final entries = await store.listEntries();
      expect(entries, hasLength(1));
      expect(
        String.fromCharCodes(await store.readFileBytes(entries.single)),
        'a',
      );
      store.lock();
    }
    // No migration leftovers.
    final leftovers = await Directory('${root.path}/vault')
        .list(recursive: true)
        .where(
          (e) =>
              e.path.endsWith('.v1bak') ||
              e.path.endsWith('.v2tmp') ||
              e.path.endsWith('migration.json'),
        )
        .toList();
    expect(leftovers, isEmpty);
  });

  test('interrupted migration resumes on the next unlock', () async {
    await buildLegacyVault(root, 'pw', <String, List<int>>{
      'one.txt': 'one'.codeUnits,
      'two.txt': 'two'.codeUnits,
    });
    // Crash after the first file's verified temp is written but
    // before its swap, then again after an original is moved
    // aside; each time the vault must still open and finish.
    for (final crashStep in <String>[
      'migration:journal-written',
      'migration:manifest-written',
    ]) {
      final crashing = VaultStore(
        root,
        kdf: fastKdf,
        onMigrationStep: (step) {
          if (step == crashStep) {
            throw StateError('simulated crash at $step');
          }
        },
      );
      // Unlock still succeeds (legacy/mixed session); migration
      // is left pending for the next unlock.
      expect(await crashing.unlock('pw'), isTrue);
      crashing.lock();
    }
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.unlock('pw'), isTrue);
    expect(await store.migrationPending, isFalse);
    final entries = await store.listEntries();
    expect(entries.map((e) => e.name), containsAll(<String>['one.txt', 'two.txt']));
    for (final entry in entries) {
      expect(
        String.fromCharCodes(await store.readFileBytes(entry)),
        entry.name == 'one.txt' ? 'one' : 'two',
      );
    }
  });

  test('crash mid-swap (original aside) recovers the verified temp',
      () async {
    await buildLegacyVault(root, 'pw', <String, List<int>>{
      'keep.txt': 'keep me'.codeUnits,
    });
    var crashed = false;
    final crashing = VaultStore(
      root,
      kdf: fastKdf,
      onMigrationStep: (step) {
        if (!crashed && step.startsWith('migration:old-aside:')) {
          crashed = true;
          throw StateError('simulated crash mid-swap');
        }
      },
    );
    expect(await crashing.unlock('pw'), isTrue);
    crashing.lock();
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.unlock('pw'), isTrue);
    expect(await store.migrationPending, isFalse);
    final entries = await store.listEntries();
    expect(entries, hasLength(1));
    expect(
      String.fromCharCodes(await store.readFileBytes(entries.single)),
      'keep me',
    );
  });

  test('not enough free space defers migration but still unlocks',
      () async {
    await buildLegacyVault(root, 'pw', <String, List<int>>{
      'a.txt': 'a'.codeUnits,
    });
    final store = VaultStore(
      root,
      kdf: fastKdf,
      freeSpaceBytes: () async => 10,
    );
    expect(await store.unlock('pw'), isTrue);
    // Still legacy: no manifest, files readable via password.
    expect(await File('${root.path}/vault/vault.json').exists(), isFalse);
    final entries = await store.listEntries();
    expect(
      String.fromCharCodes(await store.readFileBytes(entries.single)),
      'a',
    );
    store.lock();
    // With space available the next unlock migrates.
    final roomy = VaultStore(
      root,
      kdf: fastKdf,
      freeSpaceBytes: () async => 1 << 30,
    );
    expect(await roomy.unlock('pw'), isTrue);
    expect(await File('${root.path}/vault/vault.json').exists(), isTrue);
  });

  test('password change re-wraps; old password stops working', () async {
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.createVault('old'), isTrue);
    final source = File('${temp.path}/f.txt');
    await source.writeAsString('content', flush: true);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'f.txt',
    );
    expect(await store.changePassword('wrong', 'new'), isFalse);
    expect(await store.changePassword('old', 'new'), isTrue);
    store.lock();
    final reopened = VaultStore(root, kdf: fastKdf);
    expect(await reopened.unlock('old'), isFalse);
    expect(await reopened.unlock('new'), isTrue);
    expect(
      String.fromCharCodes(await reopened.readFileBytes(entry)),
      'content',
    );
  });

  test('crash during password change leaves exactly one password working',
      () async {
    for (final crashStep in <String>[
      'password-change:temp-written',
      'password-change:old-aside',
      'password-change:committed',
    ]) {
      final dir = Directory('${temp.path}/case-$crashStep');
      final store = VaultStore(
        dir,
        kdf: fastKdf,
        onMigrationStep: (step) {
          if (step == crashStep) {
            throw StateError('simulated crash at $step');
          }
        },
      );
      expect(await store.createVault('old'), isTrue);
      await expectLater(
        store.changePassword('old', 'new'),
        throwsStateError,
      );
      store.lock();
      // Exactly one of old/new opens the vault afterwards.
      final withOld = VaultStore(dir, kdf: fastKdf);
      final oldWorks = await withOld.unlock('old');
      withOld.lock();
      final withNew = VaultStore(dir, kdf: fastKdf);
      final newWorks = await withNew.unlock('new');
      withNew.lock();
      expect(oldWorks ^ newWorks, isTrue, reason: crashStep);
      expect(
        newWorks,
        crashStep == 'password-change:committed',
        reason: crashStep,
      );
    }
  });

  test('unlockWithVaultDek verifies against the verifier', () async {
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.createVault('pw'), isTrue);
    final dek = store.vaultDekForBiometricEnroll()!;
    store.lock();
    // A wrong DEK fails closed and is cleared.
    final wrong = List<int>.filled(32, 7);
    expect(await store.unlockWithVaultDek(wrong), isFalse);
    expect(store.isUnlocked, isFalse);
    expect(wrong.every((b) => b == 0), isTrue);
    // The real DEK (as the biometric wrapper would release it)
    // opens the vault without the password.
    expect(await store.unlockWithVaultDek(dek), isTrue);
    expect(store.isUnlocked, isTrue);
  });

  group('biometric service (fake platform channel)', () {
    const channel = MethodChannel('bitlock/biometric-test');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('invalidated key surfaces as BiometricInvalidatedException',
        () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'unlock') {
          throw PlatformException(code: 'invalidated');
        }
        return null;
      });
      const service = BiometricService(channel: channel);
      await expectLater(
        service.unlock(List<int>.filled(60, 1), List<int>.filled(16, 2)),
        throwsA(isA<BiometricInvalidatedException>()),
      );
    });

    test('cancel/failure returns null, enrolment returns the blob',
        () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'isAvailable':
            return true;
          case 'enroll':
            return Uint8List.fromList(List<int>.filled(60, 3));
          case 'unlock':
            return null;
          default:
            return null;
        }
      });
      const service = BiometricService(channel: channel);
      expect(await service.isAvailable(), isTrue);
      final blob = await service.enroll(
        List<int>.filled(32, 1),
        List<int>.filled(16, 2),
      );
      expect(blob, hasLength(60));
      expect(
        await service.unlock(blob!, List<int>.filled(16, 2)),
        isNull,
      );
    });
  });

  test('password change is refused while migration is pending', () async {
    final store = VaultStore(root, kdf: fastKdf);
    expect(await store.createVault('old'), isTrue);
    await File('${root.path}/vault/migration.json')
        .writeAsString('{}', flush: true);
    expect(await store.changePassword('old', 'new'), isFalse);
    await File('${root.path}/vault/migration.json').delete();
    expect(await store.changePassword('old', 'new'), isTrue);
  });
}
