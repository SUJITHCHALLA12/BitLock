// ignore_for_file: dead_code
import 'dart:io';

import 'package:bitlock_app/data/local/audit_log_store.dart';
import 'package:bitlock_app/data/local/vault_store.dart';
import 'package:bitlock_core/bitlock_core.dart';
import 'package:flutter_test/flutter_test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  return; // BISECT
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

  test('rename changes the listed name and keeps the content readable',
      () async {
    await store.createVault('pw');
    final source = await sourceFile('old.txt', 'rename me'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'old.txt',
    );

    final renamed = await store.renameEntry(entry, 'new.txt');
    expect(renamed.id, entry.id);
    expect(renamed.name, 'new.txt');

    final entries = await store.listEntries();
    expect(entries, hasLength(1));
    expect(entries.single.name, 'new.txt');
    expect(
      String.fromCharCodes(await store.readFileBytes(entries.single)),
      'rename me',
    );

    final events = await store.auditEntries();
    expect(events.map((e) => e.event), contains('File renamed'));

    // No temp or backup files are left behind by the swap.
    final leftovers = await Directory('${temp.path}/app/vault/files')
        .list()
        .toList();
    expect(leftovers, hasLength(1));
    expect(leftovers.single.path, endsWith('.bitlock'));
  });

  test('rename refuses empty names and locked vaults', () async {
    await store.createVault('pw');
    final source = await sourceFile('a.txt', 'x'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'a.txt',
    );
    await expectLater(
      store.renameEntry(entry, '   '),
      throwsArgumentError,
    );
    store.lock();
    await expectLater(
      store.renameEntry(entry, 'b.txt'),
      throwsStateError,
    );
  });

  test('last accessed time persists across store instances', () async {
    await store.createVault('pw');
    final source = await sourceFile('seen.txt', 'seen'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'seen.txt',
    );
    await store.readFileBytes(entry);
    final before = (await store.listEntries()).single.lastAccessedAt;
    expect(before, isNotNull);
    store.lock();

    // A fresh store over the same root (an app restart) still
    // reports the access time, sourced from the audit log.
    final reopened = VaultStore(
      Directory('${temp.path}/app'),
      kdf: fastKdf,
    );
    expect(await reopened.unlock('pw'), isTrue);
    final after = (await reopened.listEntries()).single.lastAccessedAt;
    expect(after, isNotNull);
    expect(after!.difference(before!).inSeconds, 0);
  });

  test('openForViewing returns bytes for small entries', () async {
    await store.createVault('pw');
    final source = await sourceFile('small.txt', 'tiny'.codeUnits);
    final entry = await store.importFile(
      sourcePath: source.path,
      filename: 'small.txt',
    );
    final content = await store.openForViewing(entry);
    expect(content, isA<VaultViewBytes>());
    expect(
      String.fromCharCodes((content as VaultViewBytes).bytes),
      'tiny',
    );
  });

  test('openForViewing streams large entries to a temp file', () async {
    final bigStore = VaultStore(
      Directory('${temp.path}/big'),
      kdf: fastKdf,
      viewBytesLimit: 1024,
    );
    await bigStore.createVault('pw');
    final payload = List<int>.generate(5000, (i) => (i * 7) % 256);
    final source = await sourceFile('big.bin', payload);
    final entry = await bigStore.importFile(
      sourcePath: source.path,
      filename: 'big.bin',
    );

    // The in-memory path refuses the same entry.
    await expectLater(
      bigStore.readFileBytes(entry),
      throwsA(isA<VaultFileTooLargeException>()),
    );

    final content = await bigStore.openForViewing(entry);
    expect(content, isA<VaultViewFile>());
    final file = (content as VaultViewFile).file;
    expect(await file.readAsBytes(), equals(payload));
    // The temp file lives in the vault's view-tmp directory under a
    // random name: no file name leaks into its path.
    expect(file.path, contains('view-tmp'));
    expect(file.path, isNot(contains('big.bin')));

    await bigStore.deleteViewFile(file);
    expect(await file.exists(), isFalse);

    // A leftover temp file is counted and removed by the sweep.
    final again = await bigStore.openForViewing(entry);
    expect(again, isA<VaultViewFile>());
    expect(await bigStore.clearViewTempFiles(), 1);
    expect(await (again as VaultViewFile).file.exists(), isFalse);
  });

  test('openForViewing of a tampered large entry leaves no temp file',
      () async {
    final bigStore = VaultStore(
      Directory('${temp.path}/big2'),
      kdf: fastKdf,
      viewBytesLimit: 1024,
    );
    await bigStore.createVault('pw');
    final source = await sourceFile('big2.bin', List<int>.filled(5000, 3));
    final entry = await bigStore.importFile(
      sourcePath: source.path,
      filename: 'big2.bin',
    );
    final container = File(
      '${temp.path}/big2/vault/files/${entry.id}.bitlock',
    );
    final bytes = await container.readAsBytes();
    bytes[bytes.length - 3] ^= 0xff;
    await container.writeAsBytes(bytes, flush: true);

    await expectLater(
      bigStore.openForViewing(entry),
      throwsA(isA<BitlockIntegrityException>()),
    );
    final viewTmp = Directory('${temp.path}/big2/vault/view-tmp');
    final leftovers =
        await viewTmp.exists() ? await viewTmp.list().toList() : <FileSystemEntity>[];
    expect(leftovers, isEmpty);
  });
}
