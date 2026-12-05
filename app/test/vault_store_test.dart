import 'dart:io';

import 'package:bitlock_app/data/local/audit_log_store.dart';
import 'package:bitlock_app/data/local/vault_store.dart';
import 'package:bitlock_core/bitlock_core.dart';
import 'package:flutter_test/flutter_test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  late Directory temp;
  late VaultStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-vault-test-');
    store = VaultStore(Directory('${temp.path}/app'), kdf: fastKdf);
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<File> sourceFile(String name, List<int> bytes) async {
    final file = File('${temp.path}/$name');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  test('create then unlock with the wrong password fails closed', () async {
    expect(await store.hasVault(), isFalse);
    expect(await store.createVault('correct horse'), isTrue);
    expect(await store.hasVault(), isTrue);
    expect(await store.createVault('again'), isFalse);
    store.lock();
    expect(await store.unlock('wrong'), isFalse);
    expect(store.isUnlocked, isFalse);
    expect(await store.unlock('correct horse'), isTrue);
    expect(store.isUnlocked, isTrue);
  });

  test('import, list, and read back a file through the real core', () async {
    await store.createVault('pw');
    final source = await sourceFile('note.txt', 'hello vault'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'note.txt',
    );
    expect(entry.name, 'note.txt');
    expect(entry.kind.name, 'text');

    final entries = await store.listEntries();
    expect(entries, hasLength(1));
    expect(entries.single.id, entry.id);

    final bytes = await store.readFileBytes(entry);
    expect(String.fromCharCodes(bytes), 'hello vault');

    // Nothing about the file is readable from the vault directory
    // listing itself: only opaque container names are visible.
    final vaultFiles = await Directory('${temp.path}/app/vault/files')
        .list()
        .toList();
    expect(vaultFiles, hasLength(1));
    expect(vaultFiles.single.path, endsWith('.bitlock'));
    expect(vaultFiles.single.path, isNot(contains('note')));
  });

  test(
    'a tampered container is skipped by listing and fails on read',
    () async {
      await store.createVault('pw');
      final source = await sourceFile('data.bin', List<int>.filled(500, 7));
      final entry = await store.importFile(
        sourcePath: source.path,
        filename: 'data.bin',
      );
      final container = File(
        '${temp.path}/app/vault/files/${entry.id}.bitlock',
      );
      final bytes = await container.readAsBytes();
      bytes[bytes.length - 3] ^= 0xff;
      await container.writeAsBytes(bytes, flush: true);

      expect(await store.listEntries(), hasLength(1));
      await expectLater(
        store.readFileBytes(entry),
        throwsA(isA<BitlockIntegrityException>()),
      );
    },
  );

  test('audit log records events with a verifiable hash chain', () async {
    await store.createVault('pw');
    final source = await sourceFile('a.txt', 'x'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'a.txt',
    );
    await store.readFileBytes(entry);

    expect(await store.auditChainValid(), isTrue);
    final events = await store.auditEntries(
      names: <String, String>{entry.id: entry.name},
    );
    final labels = events.map((e) => e.event).toList();
    expect(
      labels,
      containsAll(<String>['Vault created', 'File added', 'File viewed']),
    );
    // The stored detail is the entry ID; display resolution maps it
    // back to the file name only in memory.
    final added = events.firstWhere((e) => e.event == 'File added');
    expect(added.detail, 'a.txt');

    // Tampering with the stored log breaks the chain.
    final logFile = File('${temp.path}/app/vault/audit.log');
    final tampered = (await logFile.readAsString()).replaceFirst(
      'File viewed',
      'File viewed!',
    );
    await logFile.writeAsString(tampered, flush: true);
    final check = AuditLogStore(logFile);
    await check.load();
    expect(check.chainValid, isFalse);
  });

  test('operations refuse to run while the vault is locked', () async {
    await store.createVault('pw');
    store.lock();
    await expectLater(store.listEntries(), throwsStateError);
  });
}
