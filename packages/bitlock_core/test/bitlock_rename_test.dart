import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:test/test.dart';

const fastKdf = KdfParams(memoryKiB: 8, iterations: 1, parallelism: 1);

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bitlock-rename-test-');
  });

  tearDown(() async {
    if (await temp.exists()) {
      await temp.delete(recursive: true);
    }
  });

  Future<String> makeContainer(
    String name,
    List<int> plaintext, {
    String filename = 'report.pdf',
  }) async {
    final source = File('${temp.path}/$name.src');
    await source.writeAsBytes(plaintext, flush: true);
    final container = '${temp.path}/$name.bitlock';
    await encryptFile(
      source.path,
      container,
      'pw',
      kdf: fastKdf,
      filename: filename,
      mimeType: 'application/pdf',
      createdAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
    );
    return container;
  }

  /// The data-chunk region: everything after the header and metadata
  /// record, derived from the authenticated plaintext length.
  Future<List<int>> chunkRegion(String path, int plaintextLength) async {
    final bytes = await File(path).readAsBytes();
    final chunkCount = chunkCountFor(
      plaintextLength,
      BitlockFormat.defaultChunkSize,
    );
    final regionLength = plaintextLength +
        chunkCount * (BitlockFormat.nonceLength + BitlockFormat.tagLength);
    return bytes.sublist(bytes.length - regionLength);
  }

  test('rename round trip preserves content, mime, and creation time',
      () async {
    final plaintext = List<int>.generate(200000, (i) => i % 251);
    final container = await makeContainer('a', plaintext);
    final renamed = '${temp.path}/a-renamed.bitlock';

    final metadata = await renameContainer(
      container,
      renamed,
      'pw',
      newFilename: 'renamed-report.pdf',
    );
    expect(metadata.filename, 'renamed-report.pdf');
    expect(metadata.mimeType, 'application/pdf');
    expect(metadata.createdAt, DateTime.utc(2026, 1, 2, 3, 4, 5));

    final info = await readContainerInfo(renamed, 'pw');
    expect(info.metadata.filename, 'renamed-report.pdf');
    expect(info.plaintextLength, plaintext.length);

    final roundTrip = await decryptToBytes(renamed, 'pw');
    expect(roundTrip, equals(plaintext));

    // The data chunks were copied, not re-encrypted: the chunk
    // region is byte-identical to the original container's.
    expect(
      await chunkRegion(renamed, plaintext.length),
      equals(await chunkRegion(container, plaintext.length)),
    );

    // The original container is untouched and still opens.
    final originalInfo = await readContainerInfo(container, 'pw');
    expect(originalInfo.metadata.filename, 'report.pdf');
  });

  test('rename of an empty file round trips', () async {
    final container = await makeContainer('empty', const <int>[]);
    final renamed = '${temp.path}/empty-renamed.bitlock';
    await renameContainer(container, renamed, 'pw', newFilename: 'e.pdf');
    expect(await decryptToBytes(renamed, 'pw'), isEmpty);
  });

  test('rename with the wrong password fails closed with no output',
      () async {
    final container = await makeContainer('b', 'data'.codeUnits);
    final renamed = '${temp.path}/b-renamed.bitlock';
    await expectLater(
      renameContainer(container, renamed, 'wrong', newFilename: 'x.pdf'),
      throwsA(isA<BitlockIntegrityException>()),
    );
    expect(await File(renamed).exists(), isFalse);
    expect(await File('$renamed.part').exists(), isFalse);
  });

  test('rename of a container with tampered metadata fails with no output',
      () async {
    final container = await makeContainer('c', List<int>.filled(5000, 9));
    final bytes = await File(container).readAsBytes();
    // Flip a byte inside the encrypted metadata record, which sits
    // immediately after the header (9 fixed bytes + JSON + 16-byte
    // MAC). Rename authenticates header + metadata, exactly like
    // readContainerInfo, so this must fail closed.
    final jsonLength = ByteData.sublistView(
      Uint8List.fromList(bytes),
      5,
      9,
    ).getUint32(0, Endian.big);
    bytes[9 + jsonLength + 16 + 20] ^= 0xff;
    await File(container).writeAsBytes(bytes, flush: true);
    final renamed = '${temp.path}/c-renamed.bitlock';
    await expectLater(
      renameContainer(container, renamed, 'pw', newFilename: 'x.pdf'),
      throwsA(isA<BitlockIntegrityException>()),
    );
    expect(await File(renamed).exists(), isFalse);
    expect(await File('$renamed.part').exists(), isFalse);
  });

  test('rename copies chunks verbatim: chunk tampering still fails on read',
      () async {
    // Rename authenticates the header and metadata only (the same
    // contract as readContainerInfo); it never decrypts the chunk
    // chain, so a tampered chunk is copied as-is and the tampering
    // still fails closed when the content is actually read. Rename
    // must never launder a damaged container into a readable one.
    final container = await makeContainer('c2', List<int>.filled(5000, 9));
    final bytes = await File(container).readAsBytes();
    bytes[bytes.length - 2] ^= 0xff;
    await File(container).writeAsBytes(bytes, flush: true);
    final renamed = '${temp.path}/c2-renamed.bitlock';
    await renameContainer(container, renamed, 'pw', newFilename: 'x.pdf');
    await expectLater(
      decryptToBytes(renamed, 'pw'),
      throwsA(isA<BitlockIntegrityException>()),
    );
  });

  test('rename rejects trailing data after the chunk region', () async {
    final container = await makeContainer('d', 'payload'.codeUnits);
    final sink = File(container).openWrite(mode: FileMode.append);
    sink.add(<int>[0xaa]);
    await sink.close();
    final renamed = '${temp.path}/d-renamed.bitlock';
    await expectLater(
      renameContainer(container, renamed, 'pw', newFilename: 'x.pdf'),
      throwsA(isA<BitlockIntegrityException>()),
    );
    expect(await File(renamed).exists(), isFalse);
    expect(await File('$renamed.part').exists(), isFalse);
  });

  test('rename refuses an existing output', () async {
    final container = await makeContainer('e', 'data'.codeUnits);
    final renamed = '${temp.path}/e-renamed.bitlock';
    await File(renamed).writeAsBytes(<int>[1, 2, 3]);
    await expectLater(
      renameContainer(container, renamed, 'pw', newFilename: 'x.pdf'),
      throwsA(isA<FileSystemException>()),
    );
    // The pre-existing file is not ours and is left alone.
    expect(await File(renamed).readAsBytes(), <int>[1, 2, 3]);
  });

  test('rename to an oversized name is an ArgumentError with no output',
      () async {
    final container = await makeContainer('f', 'data'.codeUnits);
    final renamed = '${temp.path}/f-renamed.bitlock';
    await expectLater(
      renameContainer(
        container,
        renamed,
        'pw',
        newFilename: '${'n' * 5000}.pdf',
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect(await File(renamed).exists(), isFalse);
    expect(await File('$renamed.part').exists(), isFalse);
  });

  test('renamed metadata is not readable without the password', () async {
    final container = await makeContainer('g', 'data'.codeUnits);
    final renamed = '${temp.path}/g-renamed.bitlock';
    await renameContainer(
      container,
      renamed,
      'pw',
      newFilename: 'secret-name.pdf',
    );
    final raw = await File(renamed).readAsBytes();
    expect(
      identical(
        utf8.decode(raw, allowMalformed: true).contains('secret-name'),
        true,
      ),
      isFalse,
      reason: 'the new name must not appear in plaintext anywhere',
    );
  });
}
