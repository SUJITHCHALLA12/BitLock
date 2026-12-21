import 'dart:convert';
import 'dart:io';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:test/test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-v2-test-');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<File> source(String name, List<int> bytes) async {
    final file = File('${temp.path}/$name');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  group('vault manifest (password wrapper)', () {
    test('create, persist, unwrap round trip', () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final restored = VaultManifest.fromJson(
        jsonDecode(jsonEncode(created.manifest.toJson())),
      );
      final dek = await unwrapVaultDek(restored, 'pw');
      expect(dek, created.dek);
      expect(dek.length, 32);
    });

    test('wrong password and tampered manifest fail closed', () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      await expectLater(
        unwrapVaultDek(created.manifest, 'wrong'),
        throwsA(isA<BitlockIntegrityException>()),
      );
      final tamperedJson = created.manifest.toJson();
      final wrapped = base64Decode(tamperedJson['wrappedDek']! as String);
      wrapped[20] ^= 0xff;
      tamperedJson['wrappedDek'] = base64Encode(wrapped);
      await expectLater(
        unwrapVaultDek(VaultManifest.fromJson(tamperedJson), 'pw'),
        throwsA(isA<BitlockIntegrityException>()),
      );
      // A wrapper transplanted to another vault id must not unwrap:
      // the vault id is bound into the wrap AAD.
      final transplanted = VaultManifest(
        vaultId: secureRandomBytes(16),
        salt: created.manifest.salt,
        kdf: created.manifest.kdf,
        wrappedDek: created.manifest.wrappedDek,
      );
      await expectLater(
        unwrapVaultDek(transplanted, 'pw'),
        throwsA(isA<BitlockIntegrityException>()),
      );
    });

    test('password change re-wraps the same DEK', () async {
      final created = await createVaultManifest('old', kdf: fastKdf);
      final rewrapped = await rewrapVaultManifest(
        created.manifest,
        created.dek,
        'new',
      );
      expect(rewrapped.vaultId, created.manifest.vaultId);
      expect(await unwrapVaultDek(rewrapped, 'new'), created.dek);
      await expectLater(
        unwrapVaultDek(rewrapped, 'old'),
        throwsA(isA<BitlockIntegrityException>()),
      );
    });
  });

  group('v2 containers', () {
    test('encrypt/decrypt round trip under the vault DEK', () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final payload = List<int>.generate(200000, (i) => (i * 31) % 256);
      final input = await source('data.bin', payload);
      final container = '${temp.path}/data.bitlock';
      await encryptFileV2(
        input.path,
        container,
        created.dek,
        created.manifest.vaultId,
        filename: 'data.bin',
      );
      expect(await containerVersion(container), 2);
      final info = await readContainerInfoV2(
        container,
        created.dek,
        created.manifest.vaultId,
      );
      expect(info.metadata.filename, 'data.bin');
      expect(info.plaintextLength, payload.length);
      expect(
        await decryptToBytesV2(
          container,
          created.dek,
          created.manifest.vaultId,
        ),
        payload,
      );
      final out = '${temp.path}/out.bin';
      await decryptFileV2(
        container,
        out,
        created.dek,
        created.manifest.vaultId,
      );
      expect(await File(out).readAsBytes(), payload);
    });

    test('empty file round trip', () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final input = await source('empty.txt', const <int>[]);
      final container = '${temp.path}/empty.bitlock';
      await encryptFileV2(
        input.path,
        container,
        created.dek,
        created.manifest.vaultId,
      );
      expect(
        await decryptToBytesV2(
          container,
          created.dek,
          created.manifest.vaultId,
        ),
        isEmpty,
      );
    });

    test('wrong vault DEK, wrong vault id, and tampering fail closed',
        () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final other = await createVaultManifest('pw', kdf: fastKdf);
      final input = await source('a.txt', 'secret'.codeUnits);
      final container = '${temp.path}/a.bitlock';
      await encryptFileV2(
        input.path,
        container,
        created.dek,
        created.manifest.vaultId,
      );
      await expectLater(
        decryptToBytesV2(container, other.dek, created.manifest.vaultId),
        throwsA(isA<BitlockIntegrityException>()),
      );
      await expectLater(
        decryptToBytesV2(container, created.dek, other.manifest.vaultId),
        throwsA(isA<BitlockIntegrityException>()),
      );
      final bytes = await File(container).readAsBytes();
      // Downgrade attempt: rewrite the version byte to 1.
      final downgraded = List<int>.of(bytes)..[4] = 1;
      await File('${temp.path}/down.bitlock').writeAsBytes(downgraded);
      await expectLater(
        decryptToBytesV2(
          '${temp.path}/down.bitlock',
          created.dek,
          created.manifest.vaultId,
        ),
        throwsA(isA<BitlockIntegrityException>()),
      );
      // Tamper with a data chunk.
      final tampered = List<int>.of(bytes);
      tampered[tampered.length - 3] ^= 0xff;
      await File('${temp.path}/tampered.bitlock').writeAsBytes(tampered);
      await expectLater(
        decryptToBytesV2(
          '${temp.path}/tampered.bitlock',
          created.dek,
          created.manifest.vaultId,
        ),
        throwsA(isA<BitlockIntegrityException>()),
      );
      // Tamper inside the header JSON (wrapped DEK region).
      final headerTampered = List<int>.of(bytes);
      headerTampered[40] ^= 0x01;
      await File('${temp.path}/ht.bitlock').writeAsBytes(headerTampered);
      await expectLater(
        readContainerInfoV2(
          '${temp.path}/ht.bitlock',
          created.dek,
          created.manifest.vaultId,
        ),
        throwsA(isA<BitlockIntegrityException>()),
      );
    });

    test('rename v2 keeps content and changes only metadata', () async {
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final input = await source('old.txt', 'rename me'.codeUnits);
      final container = '${temp.path}/r.bitlock';
      await encryptFileV2(
        input.path,
        container,
        created.dek,
        created.manifest.vaultId,
        filename: 'old.txt',
      );
      final renamed = '${temp.path}/r2.bitlock';
      final metadata = await renameContainerV2(
        container,
        renamed,
        created.dek,
        created.manifest.vaultId,
        newFilename: 'new.txt',
      );
      expect(metadata.filename, 'new.txt');
      expect(
        String.fromCharCodes(
          await decryptToBytesV2(
            renamed,
            created.dek,
            created.manifest.vaultId,
          ),
        ),
        'rename me',
      );
    });
  });

  group('v1 -> v2 migration (container level)', () {
    test('migrated container decrypts under the vault DEK only', () async {
      final payload = List<int>.generate(150000, (i) => (i * 17) % 256);
      final input = await source('legacy.bin', payload);
      final v1 = '${temp.path}/legacy.bitlock';
      await encryptFile(input.path, v1, 'pw', kdf: fastKdf);
      expect(await containerVersion(v1), 1);

      final created = await createVaultManifest('pw', kdf: fastKdf);
      final v2 = '${temp.path}/legacy-v2.bitlock';
      final metadata = await migrateContainerV1ToV2(
        v1,
        v2,
        'pw',
        created.dek,
        created.manifest.vaultId,
      );
      expect(metadata.filename, 'legacy.bin');
      expect(await containerVersion(v2), 2);
      expect(
        await decryptToBytesV2(v2, created.dek, created.manifest.vaultId),
        payload,
      );
      // The password alone no longer opens the migrated container
      // through the v1 path.
      await expectLater(
        decryptToBytes(v2, 'pw'),
        throwsA(isA<BitlockIntegrityException>()),
      );
      // The v1 original is untouched by migration.
      expect(await decryptToBytes(v1, 'pw'), payload);
    });

    test('migration with the wrong password writes nothing', () async {
      final input = await source('x.txt', 'x'.codeUnits);
      final v1 = '${temp.path}/x.bitlock';
      await encryptFile(input.path, v1, 'pw', kdf: fastKdf);
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final v2 = '${temp.path}/x-v2.bitlock';
      await expectLater(
        migrateContainerV1ToV2(
          v1,
          v2,
          'wrong',
          created.dek,
          created.manifest.vaultId,
        ),
        throwsA(isA<BitlockIntegrityException>()),
      );
      expect(await File(v2).exists(), isFalse);
      expect(await File('$v2.part').exists(), isFalse);
    });

    test('migration of a chunk-tampered container writes nothing', () async {
      final input = await source('y.txt', List<int>.filled(5000, 9));
      final v1 = '${temp.path}/y.bitlock';
      await encryptFile(input.path, v1, 'pw', kdf: fastKdf);
      final bytes = await File(v1).readAsBytes();
      bytes[bytes.length - 3] ^= 0xff;
      await File(v1).writeAsBytes(bytes, flush: true);
      final created = await createVaultManifest('pw', kdf: fastKdf);
      final v2 = '${temp.path}/y-v2.bitlock';
      await expectLater(
        migrateContainerV1ToV2(
          v1,
          v2,
          'pw',
          created.dek,
          created.manifest.vaultId,
        ),
        throwsA(isA<BitlockIntegrityException>()),
      );
      expect(await File(v2).exists(), isFalse);
      expect(await File('$v2.part').exists(), isFalse);
    });
  });

  test('v2 header known-answer vector is stable', () async {
    final vector = jsonDecode(
      await File('test/vectors/header_mac_v2.json').readAsString(),
    ) as Map<String, dynamic>;
    List<int> hex(String v) => <int>[
          for (var i = 0; i < v.length; i += 2)
            int.parse(v.substring(i, i + 2), radix: 16),
        ];
    final header = BitlockHeaderV2(
      fileId: hex(vector['fileId'] as String),
      vaultId: hex(vector['vaultId'] as String),
      wrappedDek: hex(vector['wrappedDek'] as String),
      chunkSize: vector['chunkSize'] as int,
      plaintextLength: vector['plaintextLength'] as int,
      chunkAadMac: hex(vector['chunkAadMac'] as String),
    );
    expect(header.prefixBytes(), hex(vector['prefix'] as String), reason: 'prefix');
    final subkeys = await deriveVaultSubkeys(hex(vector['vaultDek'] as String));
    expect(await subkeys.kek.extractBytes(), hex(vector['fileKek'] as String), reason: 'fileKek');
    expect(
      await subkeys.headerMacKey.extractBytes(),
      hex(vector['headerMacKey'] as String),
    );
    expect(
      await computeHeaderMac(subkeys.headerMacKey, header.prefixBytes()),
      hex(vector['mac16'] as String),
    );
    final parsed = BitlockHeaderV2.parse(
      <int>[...header.prefixBytes(), ...hex(vector['mac16'] as String)],
    );
    expect(parsed.header.vaultId, header.vaultId);
    expect(parsed.mac, hex(vector['mac16'] as String));
  });
}
