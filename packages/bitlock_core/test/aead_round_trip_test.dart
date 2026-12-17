import 'dart:convert';

import 'package:bitlock_core/bitlock_core.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

List<int> _hex(String value) => [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16)
    ];

void main() {
  final key = SecretKey(List<int>.generate(32, (i) => i));
  final nonce = List<int>.generate(12, (i) => i);

  group('AES-256-GCM round trip', () {
    test('empty plaintext', () async {
      final record = await encryptAead(const [], key, nonce);
      // Record layout is nonce (12) + ciphertext (0) + tag (16).
      expect(record.length, 28);
      expect(await decryptAead(record, key), isEmpty);
    });

    test('single byte and small inputs', () async {
      for (final plaintext in <List<int>>[
        [0],
        [255],
        utf8.encode('BitLock'),
        List<int>.generate(255, (i) => i),
      ]) {
        final record = await encryptAead(plaintext, key, nonce);
        expect(record.length, 12 + plaintext.length + 16);
        expect(await decryptAead(record, key), plaintext);
      }
    });

    test('large input (1 MiB)', () async {
      final plaintext =
          List<int>.generate(1024 * 1024, (i) => (i * 31 + 7) & 0xff);
      final record = await encryptAead(plaintext, key, nonce);
      expect(await decryptAead(record, key), plaintext);
    });

    test('round trip with associated data', () async {
      final plaintext = utf8.encode('metadata stays authenticated');
      final aad = utf8.encode('bitlock-test-aad');
      final record = await encryptAead(plaintext, key, nonce, aad: aad);
      expect(await decryptAead(record, key, aad: aad), plaintext);
    });
  });

  group('fixed test vectors', () {
    // Known key/nonce/plaintext -> known record (nonce + ciphertext + tag).
    // Any change to the AEAD construction, record layout, or tag length
    // must break these tests; that is the point. The all-zero vectors are
    // the standard AES-256-GCM known-answer values.
    test('all-zero key and nonce, 16 zero bytes', () async {
      final record = await encryptAead(
        List<int>.filled(16, 0),
        SecretKey(List<int>.filled(32, 0)),
        List<int>.filled(12, 0),
      );
      expect(
        record,
        _hex('000000000000000000000000'
            'cea7403d4d606b6e074ec5d3baf39d18'
            'd0d1c8a799996bf0265b98b5d48ab919'),
      );
    });

    test('all-zero key and nonce, empty plaintext', () async {
      final record = await encryptAead(
        const [],
        SecretKey(List<int>.filled(32, 0)),
        List<int>.filled(12, 0),
      );
      expect(
        record,
        _hex('000000000000000000000000'
            '530f8afbc74536b9a963b4f1c4cb738b'),
      );
    });

    test('sequential key and nonce with associated data', () async {
      final record = await encryptAead(
        utf8.encode('BitLock fixed vector'),
        key,
        nonce,
        aad: utf8.encode('bitlock-test-aad'),
      );
      expect(
        record,
        _hex('000102030405060708090a0b'
            '056ba257aa86a93beb28efeed5c90e08e0a2e8469a6'
            '0169c76ff3fda415439f3562ae4ad'),
      );
      // The same fixed record must also decrypt back to the plaintext, so
      // a decrypt-side change is caught even if encrypt still matches.
      expect(
        await decryptAead(record, key, aad: utf8.encode('bitlock-test-aad')),
        utf8.encode('BitLock fixed vector'),
      );
    });
  });

  group('authentication failures', () {
    Future<List<int>> sampleRecord() => encryptAead(
          utf8.encode('tamper-evident'),
          key,
          nonce,
          aad: utf8.encode('bitlock-test-aad'),
        );

    test('flipping a ciphertext byte fails decryption', () async {
      final record = await sampleRecord();
      record[12] ^= 1; // First ciphertext byte, after the nonce.
      await expectLater(
        decryptAead(record, key, aad: utf8.encode('bitlock-test-aad')),
        throwsA(anything),
      );
    });

    test('flipping a tag byte fails decryption', () async {
      final record = await sampleRecord();
      record[record.length - 1] ^= 1;
      await expectLater(
        decryptAead(record, key, aad: utf8.encode('bitlock-test-aad')),
        throwsA(anything),
      );
    });

    test('flipping a nonce byte fails decryption', () async {
      final record = await sampleRecord();
      record[0] ^= 1;
      await expectLater(
        decryptAead(record, key, aad: utf8.encode('bitlock-test-aad')),
        throwsA(anything),
      );
    });

    test('wrong key fails decryption cleanly', () async {
      final record = await sampleRecord();
      final wrongKey = SecretKey(List<int>.generate(32, (i) => 255 - i));
      await expectLater(
        decryptAead(record, wrongKey, aad: utf8.encode('bitlock-test-aad')),
        throwsA(anything),
      );
    });

    test('wrong or missing associated data fails decryption', () async {
      final record = await sampleRecord();
      await expectLater(
        decryptAead(record, key, aad: utf8.encode('other-aad')),
        throwsA(anything),
      );
      await expectLater(decryptAead(record, key), throwsA(anything));
    });

    test('truncated record is rejected before decryption', () async {
      final record = await sampleRecord();
      await expectLater(
        decryptAead(record.sublist(0, 27), key),
        throwsA(isA<FormatException>()),
      );
    });

    test('nonce must be exactly 12 bytes', () async {
      await expectLater(
        encryptAead(const [1], key, List<int>.filled(11, 0)),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        encryptAead(const [1], key, List<int>.filled(13, 0)),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
