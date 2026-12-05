import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:test/test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-memory-test-');
  });
  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  var counter = 0;

  Future<File> makeContainer(List<int> plaintext,
      {String password = 'pw'}) async {
    counter += 1;
    final src = File('${temp.path}/in-$counter.bin');
    final encrypted = File('${temp.path}/out-$counter.bitlock');
    await src.writeAsBytes(plaintext, flush: true);
    await encryptFile(src.path, encrypted.path, password,
        chunkSize: 1024,
        kdf: fastKdf,
        filename: 'note.txt',
        mimeType: 'text/plain');
    return encrypted;
  }

  test('readContainerInfo returns metadata and plaintext length', () async {
    final original = List<int>.generate(2500, (i) => (i * 31 + 7) & 0xff);
    final encrypted = await makeContainer(original);
    final info = await readContainerInfo(encrypted.path, 'pw');
    expect(info.metadata.filename, 'note.txt');
    expect(info.metadata.mimeType, 'text/plain');
    expect(info.plaintextLength, original.length);
  });

  test('readContainerInfo rejects a wrong password', () async {
    final encrypted = await makeContainer([1, 2, 3]);
    await expectLater(
      readContainerInfo(encrypted.path, 'wrong'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });

  test('readContainerInfo rejects a tampered metadata record', () async {
    final encrypted = await makeContainer([1, 2, 3, 4]);
    final bytes = await encrypted.readAsBytes();
    // The metadata record starts right after the fixed prefix, the header
    // JSON, and the header MAC: 9 + jsonLength + 16 bytes in.
    final jsonLength = ByteData.sublistView(Uint8List.fromList(bytes), 5, 9)
        .getUint32(0, Endian.big);
    final metadataStart = 9 + jsonLength + 16;
    bytes[metadataStart + 14] ^= 0xff;
    await encrypted.writeAsBytes(bytes, flush: true);
    await expectLater(
      readContainerInfo(encrypted.path, 'pw'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });

  test('decryptToBytes round trips empty and multi-chunk files', () async {
    for (final size in [0, 1, 1024, 1025, 3 * 1024 + 17]) {
      final original = List<int>.generate(size, (i) => (i * 37 + 11) & 0xff);
      final encrypted = await makeContainer(original);
      final restored = await decryptToBytes(encrypted.path, 'pw');
      expect(restored, original, reason: 'size $size');
    }
  });

  test('decryptToBytes rejects a wrong password', () async {
    final encrypted = await makeContainer([9, 9, 9]);
    await expectLater(
      decryptToBytes(encrypted.path, 'nope'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });

  test('decryptToBytes rejects a tampered chunk', () async {
    final encrypted = await makeContainer(List<int>.filled(3000, 42));
    final bytes = await encrypted.readAsBytes();
    bytes[bytes.length - 5] ^= 0x01;
    await encrypted.writeAsBytes(bytes, flush: true);
    await expectLater(
      decryptToBytes(encrypted.path, 'pw'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });

  test('decryptToBytes rejects trailing data', () async {
    final encrypted = await makeContainer([5, 6, 7]);
    await encrypted.writeAsBytes([0], mode: FileMode.append, flush: true);
    await expectLater(
      decryptToBytes(encrypted.path, 'pw'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });
}
