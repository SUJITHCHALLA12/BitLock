import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../crypto/aead.dart';
import '../crypto/header_mac.dart';
import '../crypto/kdf.dart';
import '../crypto/keys.dart';
import '../crypto/vault_key.dart';
import '../errors.dart';
import '../streaming/bitlock_streaming.dart' show BitlockContainerInfo;
import 'bitlock_format.dart';

/// Format-v2 containers (issue #12).
///
/// A v2 container keeps the v1 shape — header, encrypted metadata
/// record, AEAD data chunks under a random per-file DEK — but the
/// per-file DEK is wrapped under a subkey of the random vault DEK
/// instead of a password-derived key. Unlocking the vault (by
/// password wrapper or biometric wrapper, either one) therefore
/// opens every container, and no container operation runs Argon2id.
///
/// Header JSON keys: `id` file id, `vlt` vault id, `w` wrapped
/// per-file DEK, `cs` chunk size, `pl` plaintext length, `cm`
/// chunk-AAD MAC (16 bytes, see below). The version byte is `0x02`
/// and is covered by the header MAC, as are all JSON fields, so a
/// v2 header cannot be rewritten as v1 (or into another vault)
/// without failing authentication.
///
/// AAD bindings:
/// - DEK wrap: `ASCII("DEK2") || vaultId || fileId`
/// - metadata: `ASCII("META2") || vaultId || fileId || headerMAC`
/// - chunks: `ASCII("CHUNK") || fileId || uint32(index) ||
///   byte(isLast) || cm`, the exact v1 chunk AAD, where `cm` is
///   the v1 header MAC for a migrated container and a fresh random
///   value (authenticated by the v2 header MAC) for a new one.
///   Keeping the chunk AAD stable is what lets migration rewrite
///   only the header and metadata record and copy chunk bytes
///   verbatim — plaintext never touches disk, and every chunk is
///   still authenticated during migration before the swap.

/// Authenticated v2 header fields.
class BitlockHeaderV2 {
  /// Creates a v2 header.
  const BitlockHeaderV2({
    required this.fileId,
    required this.vaultId,
    required this.wrappedDek,
    required this.chunkSize,
    required this.plaintextLength,
    required this.chunkAadMac,
  });

  /// Container version byte for format v2.
  static const int version = 2;

  /// Random file identifier.
  final List<int> fileId;

  /// Vault this container belongs to.
  final List<int> vaultId;

  /// Per-file DEK wrapped under the vault subkey (60 bytes).
  final List<int> wrappedDek;

  /// Plaintext size of each full chunk.
  final int chunkSize;

  /// Original file size.
  final int plaintextLength;

  /// The 16-byte value bound into every chunk's AAD (see file doc).
  final List<int> chunkAadMac;

  /// Number of encrypted chunks, including the empty-file chunk.
  int get chunkCount => chunkCountFor(plaintextLength, chunkSize);

  /// Encodes the authenticated header JSON.
  Map<String, Object> toJson() => <String, Object>{
        'id': base64Encode(fileId),
        'vlt': base64Encode(vaultId),
        'w': base64Encode(wrappedDek),
        'cs': chunkSize,
        'pl': plaintextLength,
        'cm': base64Encode(chunkAadMac),
      };

  /// Encodes magic, version, JSON length, and JSON (without MAC).
  List<int> prefixBytes() {
    final jsonBytes = utf8.encode(jsonEncode(toJson()));
    if (jsonBytes.length > BitlockFormat.maxHeaderJsonLength) {
      throw const FormatException('Header too large');
    }
    final out = BytesBuilder(copy: false)
      ..add(BitlockFormat.magic)
      ..add(<int>[version]);
    final len = ByteData(4)..setUint32(0, jsonBytes.length, Endian.big);
    out.add(len.buffer.asUint8List());
    out.add(jsonBytes);
    return out.takeBytes();
  }

  /// Parses a complete v2 header prefix + MAC from a byte buffer.
  static ParsedHeaderV2 parse(List<int> bytes) {
    try {
      if (bytes.length < 9 + BitlockFormat.tagLength) {
        throw const FormatException('Short header');
      }
      for (var i = 0; i < 4; i++) {
        if (bytes[i] != BitlockFormat.magic[i]) {
          throw const FormatException('Bad magic');
        }
      }
      if (bytes[4] != version) {
        throw const FormatException('Bad version');
      }
      final jsonLength =
          ByteData.sublistView(Uint8List.fromList(bytes), 5, 9)
              .getUint32(0, Endian.big);
      if (jsonLength == 0 ||
          jsonLength > BitlockFormat.maxHeaderJsonLength) {
        throw const FormatException('Bad header length');
      }
      final total = 9 + jsonLength + BitlockFormat.tagLength;
      if (bytes.length != total) {
        throw const FormatException('Truncated header');
      }
      final map = jsonDecode(utf8.decode(bytes.sublist(9, 9 + jsonLength)));
      if (map is! Map<String, dynamic> ||
          map.length != 6 ||
          !map.keys.toSet().containsAll({'id', 'vlt', 'w', 'cs', 'pl', 'cm'})) {
        throw const FormatException('Invalid header');
      }
      final id = base64Decode(map['id'] as String);
      final vlt = base64Decode(map['vlt'] as String);
      final wrapped = base64Decode(map['w'] as String);
      final cm = base64Decode(map['cm'] as String);
      final cs = map['cs'];
      final pl = map['pl'];
      if (id.length != BitlockFormat.fileIdLength ||
          vlt.length != 16 ||
          wrapped.length != 60 ||
          cm.length != BitlockFormat.tagLength ||
          cs is! int ||
          cs < 1 ||
          cs > BitlockFormat.maxChunkSize ||
          pl is! int ||
          pl < 0) {
        throw const FormatException('Invalid header fields');
      }
      final header = BitlockHeaderV2(
        fileId: id,
        vaultId: vlt,
        wrappedDek: wrapped,
        chunkSize: cs,
        plaintextLength: pl,
        chunkAadMac: cm,
      );
      return ParsedHeaderV2(
        header,
        bytes.sublist(0, 9 + jsonLength),
        bytes.sublist(9 + jsonLength),
        total,
      );
    } on BitlockIntegrityException {
      rethrow;
    } on Object {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
  }
}

/// Parsed v2 header with authentication bytes and file offset.
class ParsedHeaderV2 {
  /// Creates parsed header data.
  const ParsedHeaderV2(this.header, this.prefix, this.mac, this.length);

  /// Decoded header fields.
  final BitlockHeaderV2 header;

  /// Exact bytes covered by the header MAC.
  final List<int> prefix;

  /// Stored truncated header MAC.
  final List<int> mac;

  /// Header length in bytes.
  final int length;
}

/// Reads only the container version byte (1 or 2), or throws
/// [BitlockIntegrityException] when the file is not a BitLock
/// container at all. Used to dispatch mixed v1/v2 vaults during
/// and after migration; it authenticates nothing by itself.
Future<int> containerVersion(String path) async {
  final file = File(path);
  final handle = await file.open(mode: FileMode.read);
  try {
    final head = await handle.read(5);
    if (head.length < 5) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    for (var i = 0; i < 4; i++) {
      if (head[i] != BitlockFormat.magic[i]) {
        throw const BitlockIntegrityException(
          'Invalid or unauthenticated BitLock data',
        );
      }
    }
    if (head[4] != 1 && head[4] != BitlockHeaderV2.version) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    return head[4];
  } finally {
    await handle.close();
  }
}

List<int> _chunkAad(List<int> id, int index, bool last, List<int> mac) =>
    <int>[
      ...ascii.encode('CHUNK'),
      ...id,
      ...uint32Bytes(index),
      last ? 1 : 0,
      ...mac,
    ];

List<int> _metaAadV2(List<int> vaultId, List<int> id, List<int> headerMac) =>
    <int>[...ascii.encode('META2'), ...vaultId, ...id, ...headerMac];

List<int> _dekAadV2(List<int> vaultId, List<int> id) =>
    <int>[...ascii.encode('DEK2'), ...vaultId, ...id];

Future<List<int>> _readExact(RandomAccessFile file, int count) async {
  final result = <int>[];
  while (result.length < count) {
    final next = await file.read(count - result.length);
    if (next.isEmpty) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    result.addAll(next);
  }
  return result;
}

const _mimeTypes = <String, String>{
  'pdf': 'application/pdf',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'txt': 'text/plain',
  'zip': 'application/zip',
};

String _mimeType(String filename) {
  final extension =
      filename.contains('.') ? filename.split('.').last.toLowerCase() : '';
  return _mimeTypes[extension] ?? 'application/octet-stream';
}

String _leafName(String path) => path.split(RegExp(r'[/\\]')).last;

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

class _OpenedV2 {
  _OpenedV2({required this.parsed, required this.dek, required this.metadata});

  final ParsedHeaderV2 parsed;
  final List<int> dek;
  final BitlockMetadata metadata;
}

/// Authenticates a v2 header + metadata record under [vaultDek],
/// leaving [input] at the first data chunk. The container must
/// belong to [vaultId]; a container from another vault fails
/// closed even if its header MAC would verify under some key.
Future<_OpenedV2> _openV2(
  RandomAccessFile input,
  List<int> vaultDek,
  List<int> vaultId,
) async {
  final fixed = await _readExact(input, 9);
  final jsonLength = ByteData.sublistView(Uint8List.fromList(fixed), 5, 9)
      .getUint32(0, Endian.big);
  if (jsonLength == 0 || jsonLength > BitlockFormat.maxHeaderJsonLength) {
    throw const BitlockIntegrityException(
      'Invalid or unauthenticated BitLock data',
    );
  }
  final headerBytes = <int>[
    ...fixed,
    ...await _readExact(input, jsonLength + BitlockFormat.tagLength),
  ];
  final parsed = BitlockHeaderV2.parse(headerBytes);
  if (!_bytesEqual(parsed.header.vaultId, vaultId)) {
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
  final subkeys = await deriveVaultSubkeys(vaultDek);
  final expectedMac =
      await computeHeaderMac(subkeys.headerMacKey, parsed.prefix);
  if (!constantTimeMacEquals(expectedMac, parsed.mac)) {
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
  final List<int> dek;
  try {
    dek = await decryptAead(
      parsed.header.wrappedDek,
      subkeys.kek,
      aad: _dekAadV2(vaultId, parsed.header.fileId),
    );
    if (dek.length != 32) {
      throw const FormatException('Invalid DEK');
    }
  } on Object {
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
  try {
    final metaLength = _metadataRecordLength(input, parsed.header);
    final record = await _readExact(input, metaLength);
    final metadataBytes = await decryptAead(
      record,
      SecretKey(dek),
      aad: _metaAadV2(vaultId, parsed.header.fileId, parsed.mac),
    );
    try {
      return _OpenedV2(
        parsed: parsed,
        dek: dek,
        metadata:
            BitlockMetadata.fromJson(jsonDecode(utf8.decode(metadataBytes))),
      );
    } finally {
      metadataBytes.fillRange(0, metadataBytes.length, 0);
    }
  } on Object {
    dek.fillRange(0, dek.length, 0);
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
}

int _metadataRecordLength(RandomAccessFile input, BitlockHeaderV2 header) {
  final length = input.lengthSync() -
      input.positionSync() -
      header.plaintextLength -
      header.chunkCount * (BitlockFormat.nonceLength + BitlockFormat.tagLength);
  if (length < BitlockFormat.metadataRecordOverhead ||
      length > 4096 + BitlockFormat.metadataRecordOverhead) {
    throw const BitlockIntegrityException(
      'Invalid or unauthenticated BitLock data',
    );
  }
  return length;
}

/// Encrypts a file into a format-v2 container under [vaultDek].
/// The output is installed only after encryption succeeds, exactly
/// like the v1 `encryptFile`.
Future<void> encryptFileV2(
  String inputPath,
  String outputPath,
  List<int> vaultDek,
  List<int> vaultId, {
  int chunkSize = BitlockFormat.defaultChunkSize,
  String? filename,
  String? mimeType,
  DateTime? createdAt,
}) async {
  if (chunkSize < 1 || chunkSize > BitlockFormat.maxChunkSize) {
    throw ArgumentError.value(chunkSize, 'chunkSize');
  }
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) {
    throw FileSystemException('Output already exists', outputPath);
  }
  if (await File(partPath).exists()) {
    throw FileSystemException('Temporary output already exists', partPath);
  }
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  List<int>? dek;
  var ownsPart = false;
  var inputOpen = true;
  try {
    final length = await input.length();
    final count = chunkCountFor(length, chunkSize);
    if (count - 1 > 0xffffffff) {
      throw ArgumentError('File needs too many chunks');
    }
    final fileId = secureRandomBytes(16);
    dek = secureRandomBytes(32);
    final subkeys = await deriveVaultSubkeys(vaultDek);
    final wrapped = await encryptAead(
      dek,
      subkeys.kek,
      secureRandomBytes(12),
      aad: _dekAadV2(vaultId, fileId),
    );
    final header = BitlockHeaderV2(
      fileId: fileId,
      vaultId: vaultId,
      wrappedDek: wrapped,
      chunkSize: chunkSize,
      plaintextLength: length,
      chunkAadMac: secureRandomBytes(BitlockFormat.tagLength),
    );
    final prefix = header.prefixBytes();
    final headerMac = await computeHeaderMac(subkeys.headerMacKey, prefix);
    final metadata = BitlockMetadata(
      filename: filename ?? _leafName(inputPath),
      mimeType: mimeType ?? _mimeType(filename ?? _leafName(inputPath)),
      createdAt: (createdAt ?? DateTime.now()).toUtc(),
    );
    final metadataPlaintext = utf8.encode(jsonEncode(metadata.toJson()));
    if (metadataPlaintext.length > 4096) {
      throw ArgumentError('Metadata exceeds 4096 bytes');
    }
    late final List<int> metadataRecord;
    try {
      metadataRecord = await encryptAead(
        metadataPlaintext,
        SecretKey(dek),
        secureRandomBytes(BitlockFormat.nonceLength),
        aad: _metaAadV2(vaultId, fileId, headerMac),
      );
    } finally {
      metadataPlaintext.fillRange(0, metadataPlaintext.length, 0);
    }
    await File(partPath).create(exclusive: true);
    ownsPart = true;
    output = await File(partPath).open(mode: FileMode.writeOnly);
    await output.writeFrom(<int>[...prefix, ...headerMac]);
    await output.writeFrom(metadataRecord);
    for (var index = 0; index < count; index++) {
      final plainLength =
          length == 0 ? 0 : min(chunkSize, length - index * chunkSize);
      final plaintext = await _readExact(input, plainLength);
      late final List<int> record;
      try {
        record = await encryptAead(
          plaintext,
          SecretKey(dek),
          secureRandomBytes(BitlockFormat.nonceLength),
          aad: _chunkAad(fileId, index, index == count - 1, header.chunkAadMac),
        );
      } finally {
        plaintext.fillRange(0, plaintext.length, 0);
      }
      await output.writeFrom(record);
    }
    if ((await input.read(1)).isNotEmpty) {
      throw FileSystemException('Input changed during encryption');
    }
    await output.flush();
    await output.close();
    output = null;
    await input.close();
    inputOpen = false;
    await File(partPath).rename(outputPath);
    ownsPart = false;
  } catch (_) {
    if (output != null) {
      try {
        await output.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (inputOpen) {
      try {
        await input.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (ownsPart) {
      try {
        final part = File(partPath);
        if (await part.exists()) {
          await part.delete();
        }
      } on Object {
        // Preserve the original failure.
      }
    }
    rethrow;
  } finally {
    dek?.fillRange(0, dek.length, 0);
  }
}

Future<void> _decryptChunks(
  RandomAccessFile input,
  _OpenedV2 opened,
  Future<void> Function(List<int> plaintext) sink,
) async {
  final header = opened.parsed.header;
  final count = header.chunkCount;
  if (count - 1 > 0xffffffff) {
    throw const BitlockIntegrityException(
      'Invalid or unauthenticated BitLock data',
    );
  }
  for (var index = 0; index < count; index++) {
    final plainLength = header.plaintextLength == 0
        ? 0
        : min(header.chunkSize, header.plaintextLength - index * header.chunkSize);
    final record = await _readExact(
      input,
      BitlockFormat.nonceLength + plainLength + BitlockFormat.tagLength,
    );
    late final List<int> plaintext;
    try {
      plaintext = await decryptAead(
        record,
        SecretKey(opened.dek),
        aad: _chunkAad(
          header.fileId,
          index,
          index == count - 1,
          header.chunkAadMac,
        ),
      );
    } on Object {
      throw const BitlockIntegrityException(
        'Invalid password or BitLock data',
      );
    }
    try {
      await sink(plaintext);
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
  }
  if ((await input.read(1)).isNotEmpty) {
    throw const BitlockIntegrityException(
      'Invalid or unauthenticated BitLock data',
    );
  }
}

/// Authenticates a v2 container and writes its plaintext only
/// after full validation (`.part` staging, like v1 `decryptFile`).
Future<BitlockMetadata> decryptFileV2(
  String inputPath,
  String outputPath,
  List<int> vaultDek,
  List<int> vaultId,
) async {
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) {
    throw FileSystemException('Output already exists', outputPath);
  }
  if (await File(partPath).exists()) {
    throw FileSystemException('Temporary output already exists', partPath);
  }
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  List<int>? dek;
  var ownsPart = false;
  var inputOpen = true;
  try {
    final opened = await _openV2(input, vaultDek, vaultId);
    dek = opened.dek;
    await File(partPath).create(exclusive: true);
    ownsPart = true;
    output = await File(partPath).open(mode: FileMode.writeOnly);
    final out = output;
    await _decryptChunks(input, opened, (plaintext) => out.writeFrom(plaintext));
    await output.flush();
    await output.close();
    output = null;
    await input.close();
    inputOpen = false;
    await File(partPath).rename(outputPath);
    ownsPart = false;
    return opened.metadata;
  } catch (_) {
    if (output != null) {
      try {
        await output.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (inputOpen) {
      try {
        await input.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (ownsPart) {
      try {
        final part = File(partPath);
        if (await part.exists()) {
          await part.delete();
        }
      } on Object {
        // Preserve the original failure.
      }
    }
    rethrow;
  } finally {
    dek?.fillRange(0, dek.length, 0);
  }
}

/// Fully authenticates a v2 container and returns its plaintext
/// in memory. Caller-owned; clear when done.
Future<List<int>> decryptToBytesV2(
  String inputPath,
  List<int> vaultDek,
  List<int> vaultId,
) async {
  final input = await File(inputPath).open(mode: FileMode.read);
  List<int>? dek;
  try {
    final opened = await _openV2(input, vaultDek, vaultId);
    dek = opened.dek;
    final builder = BytesBuilder(copy: false);
    await _decryptChunks(input, opened, (plaintext) async {
      builder.add(List<int>.of(plaintext));
    });
    return builder.takeBytes();
  } finally {
    dek?.fillRange(0, dek.length, 0);
    await input.close();
  }
}

/// Authenticates a v2 header + metadata record and returns the
/// metadata and plaintext length, without reading data chunks
/// (the v2 mirror of `readContainerInfo`).
Future<BitlockContainerInfo> readContainerInfoV2(
  String inputPath,
  List<int> vaultDek,
  List<int> vaultId,
) async {
  final input = await File(inputPath).open(mode: FileMode.read);
  try {
    final opened = await _openV2(input, vaultDek, vaultId);
    try {
      return BitlockContainerInfo(
        metadata: opened.metadata,
        plaintextLength: opened.parsed.header.plaintextLength,
      );
    } finally {
      opened.dek.fillRange(0, opened.dek.length, 0);
    }
  } finally {
    await input.close();
  }
}

/// Rewrites a v2 container's encrypted metadata with a new file
/// name; header and chunk bytes are copied verbatim (v2 mirror of
/// `renameContainer`, same failure contract).
Future<BitlockMetadata> renameContainerV2(
  String inputPath,
  String outputPath,
  List<int> vaultDek,
  List<int> vaultId, {
  required String newFilename,
}) async {
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) {
    throw FileSystemException('Output already exists', outputPath);
  }
  if (await File(partPath).exists()) {
    throw FileSystemException('Temporary output already exists', partPath);
  }
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  List<int>? dek;
  var ownsPart = false;
  var inputOpen = true;
  var outputStarted = false;
  try {
    final opened = await _openV2(input, vaultDek, vaultId);
    dek = opened.dek;
    final parsed = opened.parsed;
    final header = parsed.header;
    final metadata = BitlockMetadata(
      filename: newFilename,
      mimeType: opened.metadata.mimeType,
      createdAt: opened.metadata.createdAt,
    );
    final metadataPlaintext = utf8.encode(jsonEncode(metadata.toJson()));
    try {
      if (metadataPlaintext.length > 4096) {
        throw ArgumentError('Metadata exceeds 4096 bytes');
      }
      final metadataRecord = await encryptAead(
        metadataPlaintext,
        SecretKey(dek),
        secureRandomBytes(BitlockFormat.nonceLength),
        aad: _metaAadV2(vaultId, header.fileId, parsed.mac),
      );
      await File(partPath).create(exclusive: true);
      ownsPart = true;
      outputStarted = true;
      output = await File(partPath).open(mode: FileMode.writeOnly);
      await output.writeFrom(<int>[...parsed.prefix, ...parsed.mac]);
      await output.writeFrom(metadataRecord);
      var remaining = header.plaintextLength +
          header.chunkCount *
              (BitlockFormat.nonceLength + BitlockFormat.tagLength);
      while (remaining > 0) {
        final step = min(remaining, 64 * 1024);
        await output.writeFrom(await _readExact(input, step));
        remaining -= step;
      }
      if ((await input.read(1)).isNotEmpty) {
        throw const BitlockIntegrityException(
          'Invalid or unauthenticated BitLock data',
        );
      }
    } finally {
      metadataPlaintext.fillRange(0, metadataPlaintext.length, 0);
    }
    await output.flush();
    await output.close();
    output = null;
    await input.close();
    inputOpen = false;
    await File(partPath).rename(outputPath);
    ownsPart = false;
    return metadata;
  } catch (error) {
    if (output != null) {
      try {
        await output.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (inputOpen) {
      try {
        await input.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (ownsPart) {
      try {
        final part = File(partPath);
        if (await part.exists()) {
          await part.delete();
        }
      } on Object {
        // Preserve the original failure.
      }
    }
    if (error is ArgumentError && !outputStarted) {
      rethrow;
    }
    rethrow;
  } finally {
    dek?.fillRange(0, dek.length, 0);
  }
}

/// Migrates one v1 container to format v2 at [outputPath]
/// (which must not exist), under the vault DEK.
///
/// The per-file DEK, file id, chunk size, and every data-chunk
/// byte are preserved; only the header (per-file DEK re-wrapped
/// under the vault subkey, version/AAD bindings added) and the
/// metadata record (re-sealed under the v2 AAD) are rewritten.
/// Every chunk is authenticated in memory during the copy and
/// discarded — migration proves the whole container before the
/// caller swaps it into place, and plaintext never reaches disk.
/// Any failure leaves nothing at [outputPath] and the v1 input
/// untouched.
Future<BitlockMetadata> migrateContainerV1ToV2(
  String inputPath,
  String outputPath,
  String password,
  List<int> vaultDek,
  List<int> vaultId,
) async {
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) {
    throw FileSystemException('Output already exists', outputPath);
  }
  if (await File(partPath).exists()) {
    throw FileSystemException('Temporary output already exists', partPath);
  }
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  List<int>? dek;
  var ownsPart = false;
  var inputOpen = true;
  try {
    // Open the v1 container: header MAC, DEK unwrap, metadata.
    final fixed = await _readExact(input, 9);
    final jsonLength = ByteData.sublistView(Uint8List.fromList(fixed), 5, 9)
        .getUint32(0, Endian.big);
    if (jsonLength == 0 || jsonLength > BitlockFormat.maxHeaderJsonLength) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    final headerBytes = <int>[
      ...fixed,
      ...await _readExact(input, jsonLength + BitlockFormat.tagLength),
    ];
    final parsedV1 = BitlockHeader.parse(headerBytes);
    final keys = await deriveKeys(
      password,
      parsedV1.header.salt,
      parsedV1.header.kdf,
    );
    final expectedMac =
        await computeHeaderMac(keys.headerMacKey, parsedV1.prefix);
    if (!constantTimeMacEquals(expectedMac, parsedV1.mac)) {
      throw const BitlockIntegrityException(
        'Invalid password or BitLock data',
      );
    }
    dek = await unwrapDek(
      parsedV1.header.wrappedDek,
      keys.kek,
      parsedV1.header.fileId,
    );
    final metaLengthV1 = input.lengthSync() -
        input.positionSync() -
        parsedV1.header.plaintextLength -
        parsedV1.header.chunkCount *
            (BitlockFormat.nonceLength + BitlockFormat.tagLength);
    if (metaLengthV1 < BitlockFormat.metadataRecordOverhead ||
        metaLengthV1 > 4096 + BitlockFormat.metadataRecordOverhead) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    final metadataRecordV1 = await _readExact(input, metaLengthV1);
    final BitlockMetadata metadata;
    try {
      final metadataBytes = await decryptAead(
        metadataRecordV1,
        SecretKey(dek),
        aad: <int>[
          ...ascii.encode('META'),
          ...parsedV1.header.fileId,
          ...parsedV1.mac,
        ],
      );
      try {
        metadata =
            BitlockMetadata.fromJson(jsonDecode(utf8.decode(metadataBytes)));
      } finally {
        metadataBytes.fillRange(0, metadataBytes.length, 0);
      }
    } on Object {
      throw const BitlockIntegrityException(
        'Invalid password or BitLock data',
      );
    }

    // Build the v2 header + metadata record.
    final subkeys = await deriveVaultSubkeys(vaultDek);
    final wrapped = await encryptAead(
      dek,
      subkeys.kek,
      secureRandomBytes(12),
      aad: _dekAadV2(vaultId, parsedV1.header.fileId),
    );
    final headerV2 = BitlockHeaderV2(
      fileId: parsedV1.header.fileId,
      vaultId: vaultId,
      wrappedDek: wrapped,
      chunkSize: parsedV1.header.chunkSize,
      plaintextLength: parsedV1.header.plaintextLength,
      // Chunk AADs already bind the v1 header MAC; carrying it
      // (authenticated by the v2 header MAC) keeps chunk bytes
      // valid verbatim. See the file doc.
      chunkAadMac: parsedV1.mac,
    );
    final prefix = headerV2.prefixBytes();
    final headerMac = await computeHeaderMac(subkeys.headerMacKey, prefix);
    final metadataPlaintext = utf8.encode(jsonEncode(metadata.toJson()));
    late final List<int> metadataRecord;
    try {
      metadataRecord = await encryptAead(
        metadataPlaintext,
        SecretKey(dek),
        secureRandomBytes(BitlockFormat.nonceLength),
        aad: _metaAadV2(vaultId, headerV2.fileId, headerMac),
      );
    } finally {
      metadataPlaintext.fillRange(0, metadataPlaintext.length, 0);
    }

    await File(partPath).create(exclusive: true);
    ownsPart = true;
    output = await File(partPath).open(mode: FileMode.writeOnly);
    await output.writeFrom(<int>[...prefix, ...headerMac]);
    await output.writeFrom(metadataRecord);
    // Copy chunks verbatim, authenticating each one in memory.
    final count = headerV2.chunkCount;
    for (var index = 0; index < count; index++) {
      final plainLength = headerV2.plaintextLength == 0
          ? 0
          : min(
              headerV2.chunkSize,
              headerV2.plaintextLength - index * headerV2.chunkSize,
            );
      final record = await _readExact(
        input,
        BitlockFormat.nonceLength + plainLength + BitlockFormat.tagLength,
      );
      try {
        final plaintext = await decryptAead(
          record,
          SecretKey(dek),
          aad: _chunkAad(
            headerV2.fileId,
            index,
            index == count - 1,
            headerV2.chunkAadMac,
          ),
        );
        plaintext.fillRange(0, plaintext.length, 0);
      } on Object {
        throw const BitlockIntegrityException(
          'Invalid password or BitLock data',
        );
      }
      await output.writeFrom(record);
    }
    if ((await input.read(1)).isNotEmpty) {
      throw const BitlockIntegrityException(
        'Invalid or unauthenticated BitLock data',
      );
    }
    await output.flush();
    await output.close();
    output = null;
    await input.close();
    inputOpen = false;
    await File(partPath).rename(outputPath);
    ownsPart = false;
    return metadata;
  } catch (_) {
    if (output != null) {
      try {
        await output.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (inputOpen) {
      try {
        await input.close();
      } on Object {
        // Continue cleanup after close errors.
      }
    }
    if (ownsPart) {
      try {
        final part = File(partPath);
        if (await part.exists()) {
          await part.delete();
        }
      } on Object {
        // Preserve the original failure.
      }
    }
    rethrow;
  } finally {
    dek?.fillRange(0, dek.length, 0);
  }
}
