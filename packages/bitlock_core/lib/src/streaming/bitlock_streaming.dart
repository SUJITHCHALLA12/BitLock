import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../crypto/aead.dart';
import '../crypto/header_mac.dart';
import '../crypto/kdf.dart';
import '../crypto/keys.dart';
import '../errors.dart';
import '../format/bitlock_format.dart';

const _mimeTypes = <String, String>{
  'pdf': 'application/pdf', 'png': 'image/png', 'jpg': 'image/jpeg', 'jpeg': 'image/jpeg',
  'gif': 'image/gif', 'webp': 'image/webp', 'txt': 'text/plain', 'zip': 'application/zip',
};

List<int> _chunkAad(List<int> id, int index, bool last, List<int> headerMac) =>
    [...ascii.encode('CHUNK'), ...id, ...uint32Bytes(index), last ? 1 : 0, ...headerMac];

List<int> _metaAad(List<int> id, List<int> headerMac) =>
    [...ascii.encode('META'), ...id, ...headerMac];

Future<List<int>> _readExact(RandomAccessFile file, int count) async {
  final result = <int>[];
  while (result.length < count) {
    final next = await file.read(count - result.length);
    if (next.isEmpty) throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
    result.addAll(next);
  }
  return result;
}

String _mimeType(String filename) {
  final extension = filename.contains('.') ? filename.split('.').last.toLowerCase() : '';
  return _mimeTypes[extension] ?? 'application/octet-stream';
}

String _leafName(String path) => path.split(RegExp(r'[/\\]')).last;

/// Encrypts a file into the version 1 BitLock format using bounded memory.
///
/// The original name, MIME type, and timestamp are encrypted in the metadata
/// record. The final output is installed only after encryption succeeds.
Future<void> encryptFile(String inputPath, String outputPath, String password, {
  int chunkSize = BitlockFormat.defaultChunkSize,
  KdfParams kdf = const KdfParams(),
  String? filename,
  String? mimeType,
  DateTime? createdAt,
}) async {
  if (chunkSize < 1 || chunkSize > BitlockFormat.maxChunkSize) throw ArgumentError.value(chunkSize, 'chunkSize');
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) throw FileSystemException('Output already exists', outputPath);
  if (await File(partPath).exists()) throw FileSystemException('Temporary output already exists', partPath);
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  FileKeyMaterial? material;
  var ownsPart = false;
  var inputOpen = true;
  try {
    final length = await input.length();
    final count = chunkCountFor(length, chunkSize);
    if (count - 1 > 0xffffffff) throw ArgumentError('File needs too many chunks');
    final fileKeys = await createFileKeyMaterial(password, kdf);
    material = fileKeys;
    final wrapped = await wrapDek(fileKeys.dek, fileKeys.keys.kek, fileKeys.fileId);
    final header = BitlockHeader(fileId: fileKeys.fileId, salt: fileKeys.salt, wrappedDek: wrapped,
      chunkSize: chunkSize, plaintextLength: length, kdf: kdf);
    final prefix = header.prefixBytes();
    final headerMac = await computeHeaderMac(fileKeys.keys.headerMacKey, prefix);
    final metadata = BitlockMetadata(
      filename: filename ?? _leafName(inputPath),
      mimeType: mimeType ?? _mimeType(filename ?? _leafName(inputPath)),
      createdAt: (createdAt ?? DateTime.now()).toUtc(),
    );
    final metadataPlaintext = utf8.encode(jsonEncode(metadata.toJson()));
    if (metadataPlaintext.length > 4096) throw ArgumentError('Metadata exceeds 4096 bytes');
    final metadataNonce = secureRandomBytes(BitlockFormat.nonceLength);
    late final List<int> metadataRecord;
    try {
      metadataRecord = await encryptAead(metadataPlaintext, SecretKey(fileKeys.dek), metadataNonce,
          aad: _metaAad(fileKeys.fileId, headerMac));
    } finally {
      metadataPlaintext.fillRange(0, metadataPlaintext.length, 0);
    }

    await File(partPath).create(exclusive: true);
    ownsPart = true;
    output = await File(partPath).open(mode: FileMode.writeOnly);
    await output.writeFrom([...prefix, ...headerMac]);
    await output.writeFrom(metadataRecord);
    for (var index = 0; index < count; index++) {
      final plainLength = length == 0 ? 0 : min(chunkSize, length - index * chunkSize);
      final plaintext = await _readExact(input, plainLength);
      final nonce = secureRandomBytes(BitlockFormat.nonceLength);
      late final List<int> record;
      try {
        record = await encryptAead(plaintext, SecretKey(fileKeys.dek), nonce,
            aad: _chunkAad(fileKeys.fileId, index, index == count - 1, headerMac));
      } finally {
        plaintext.fillRange(0, plaintext.length, 0);
      }
      await output.writeFrom(record);
    }
    if ((await input.read(1)).isNotEmpty) throw FileSystemException('Input changed during encryption');
    await output.flush();
    await output.close();
    output = null;
    await input.close();
    inputOpen = false;
    await File(partPath).rename(outputPath);
    ownsPart = false;
  } catch (_) {
    if (output != null) {
      try { await output.close(); } on Object { /* Continue cleanup after close errors. */ }
    }
    if (inputOpen) {
      try { await input.close(); } on Object { /* Continue cleanup after close errors. */ }
    }
    final part = File(partPath);
    if (ownsPart) {
      try { if (await part.exists()) await part.delete(); } on Object { /* Preserve the original failure. */ }
    }
    rethrow;
  } finally {
    final generated = material;
    if (generated != null) generated.dek.fillRange(0, generated.dek.length, 0);
  }
}

/// An opened container: header authenticated, DEK unwrapped, and the
/// encrypted metadata record decrypted. Ownership of [dek] passes to the
/// caller, who must clear it when done.
class _OpenedContainer {
  _OpenedContainer({required this.parsed, required this.dek, required this.metadata});

  /// The parsed header, authenticated prefix, and header MAC.
  final ParsedHeader parsed;

  /// The unwrapped data-encryption key. Caller-owned; clear after use.
  final List<int> dek;

  /// The decrypted container metadata.
  final BitlockMetadata metadata;
}

/// Maps low-level parse/type failures to the generic integrity error, so
/// callers never surface format internals. Returns null for errors that
/// are not integrity failures.
BitlockIntegrityException? _asIntegrityError(Object error) => error is BitlockIntegrityException
    ? error
    : error is FormatException || error is RangeError || error is TypeError || error is ArgumentError
        ? const BitlockIntegrityException('Invalid or unauthenticated BitLock data')
        : null;

/// Reads and authenticates the header and metadata record of the container
/// open in [input], leaving the file positioned at the first data chunk.
///
/// Throws [BitlockIntegrityException] on any authentication failure. The
/// returned DEK is caller-owned and must be cleared by the caller; if this
/// function itself fails after unwrapping, it clears the DEK before
/// throwing.
Future<_OpenedContainer> _openContainer(RandomAccessFile input, String password) async {
  final fixed = await _readExact(input, 9);
  final jsonLength = ByteData.sublistView(Uint8List.fromList(fixed), 5, 9).getUint32(0, Endian.big);
  if (jsonLength == 0 || jsonLength > BitlockFormat.maxHeaderJsonLength) {
    throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
  }
  final headerBytes = [...fixed, ...await _readExact(input, jsonLength + BitlockFormat.tagLength)];
  final parsed = BitlockHeader.parse(headerBytes);
  final keys = await deriveKeys(password, parsed.header.salt, parsed.header.kdf);
  final expectedMac = await computeHeaderMac(keys.headerMacKey, parsed.prefix);
  if (!constantTimeMacEquals(expectedMac, parsed.mac)) {
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
  final dek = await unwrapDek(parsed.header.wrappedDek, keys.kek, parsed.header.fileId);
  final metadataRecord = await _readExact(input, _metadataRecordLength(input, parsed.header));
  try {
    final metadataBytes = await decryptAead(metadataRecord, SecretKey(dek),
        aad: _metaAad(parsed.header.fileId, parsed.mac));
    try {
      return _OpenedContainer(
        parsed: parsed,
        dek: dek,
        metadata: BitlockMetadata.fromJson(jsonDecode(utf8.decode(metadataBytes))),
      );
    } finally {
      metadataBytes.fillRange(0, metadataBytes.length, 0);
    }
  } on Object {
    dek.fillRange(0, dek.length, 0);
    throw const BitlockIntegrityException('Invalid password or BitLock data');
  }
}

/// Authenticates a container and writes its plaintext only after full validation.
///
/// Plaintext is first written to `<outputPath>.part`; it is renamed only after
/// metadata, all data chunks, and end-of-file have been verified. Returns the
/// decrypted descriptive metadata for the caller.
Future<BitlockMetadata> decryptFile(String inputPath, String outputPath, String password, {
  BitlockIntegrityObserver? integrityObserver,
}) async {
  final partPath = '$outputPath.part';
  if (await File(outputPath).exists()) throw FileSystemException('Output already exists', outputPath);
  if (await File(partPath).exists()) throw FileSystemException('Temporary output already exists', partPath);
  final input = await File(inputPath).open(mode: FileMode.read);
  RandomAccessFile? output;
  List<int>? dek;
  var ownsPart = false;
  var inputOpen = true;
  try {
    final opened = await _openContainer(input, password);
    dek = opened.dek;
    final parsed = opened.parsed;
    final metadata = opened.metadata;

    await File(partPath).create(exclusive: true);
    ownsPart = true;
    output = await File(partPath).open(mode: FileMode.writeOnly);
    final header = parsed.header;
    final count = header.chunkCount;
    if (count - 1 > 0xffffffff) throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
    for (var index = 0; index < count; index++) {
      final plainLength = header.plaintextLength == 0 ? 0 : min(header.chunkSize, header.plaintextLength - index * header.chunkSize);
      final record = await _readExact(input, BitlockFormat.nonceLength + plainLength + BitlockFormat.tagLength);
      late final List<int> plaintext;
      try {
        plaintext = await decryptAead(record, SecretKey(dek),
            aad: _chunkAad(header.fileId, index, index == count - 1, parsed.mac));
      } on Object {
        throw const BitlockIntegrityException('Invalid password or BitLock data');
      }
      try {
        await output.writeFrom(plaintext);
      } finally {
        plaintext.fillRange(0, plaintext.length, 0);
      }
    }
    if ((await input.read(1)).isNotEmpty) throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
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
      try { await output.close(); } on Object { /* Continue cleanup after close errors. */ }
    }
    if (inputOpen) {
      try { await input.close(); } on Object { /* Continue cleanup after close errors. */ }
    }
    final part = File(partPath);
    if (ownsPart) {
      try { if (await part.exists()) await part.delete(); } on Object { /* Preserve the original failure. */ }
    }
    final integrityError = _asIntegrityError(error);
    if (integrityError != null) {
      if (integrityObserver != null) {
        try { await integrityObserver.onIntegrityFailure(); } on Object { /* Preserve the generic integrity failure. */ }
      }
      throw integrityError;
    }
    rethrow;
  } finally {
    final dataKey = dek;
    if (dataKey != null) dataKey.fillRange(0, dataKey.length, 0);
  }
}

/// Authenticated facts about a container, as returned by
/// [readContainerInfo]: the decrypted metadata plus the plaintext length
/// recorded in the authenticated header.
class BitlockContainerInfo {
  /// Creates container information.
  const BitlockContainerInfo({required this.metadata, required this.plaintextLength});

  /// The decrypted container metadata.
  final BitlockMetadata metadata;

  /// The plaintext length recorded in the authenticated header.
  final int plaintextLength;
}

/// Authenticates a container's header and metadata record and returns the
/// decrypted metadata and plaintext length without reading the data
/// chunks.
///
/// This authenticates the header (via its MAC) and the metadata record
/// (via its AEAD tag) only; it does not verify the chunk chain. Use it
/// for listing and unlock checks; use [decryptFile] or [decryptToBytes]
/// when the content itself is consumed.
Future<BitlockContainerInfo> readContainerInfo(String inputPath, String password) async {
  final input = await File(inputPath).open(mode: FileMode.read);
  try {
    final opened = await _openContainer(input, password);
    try {
      return BitlockContainerInfo(
        metadata: opened.metadata,
        plaintextLength: opened.parsed.header.plaintextLength,
      );
    } finally {
      opened.dek.fillRange(0, opened.dek.length, 0);
    }
  } catch (error) {
    final integrityError = _asIntegrityError(error);
    if (integrityError != null) throw integrityError;
    rethrow;
  } finally {
    await input.close();
  }
}

/// Fully authenticates a container and returns its plaintext in memory.
///
/// Every chunk is verified exactly as in [decryptFile]; nothing is
/// written to disk. The whole plaintext is held in memory, so callers
/// must only use this for files that fit comfortably in memory (for
/// example, files about to be shown in a viewer). The returned bytes
/// are caller-owned; clear them when they are no longer needed.
Future<List<int>> decryptToBytes(String inputPath, String password, {
  BitlockIntegrityObserver? integrityObserver,
}) async {
  final input = await File(inputPath).open(mode: FileMode.read);
  List<int>? dek;
  var inputOpen = true;
  try {
    final opened = await _openContainer(input, password);
    dek = opened.dek;
    final parsed = opened.parsed;
    final header = parsed.header;
    final count = header.chunkCount;
    if (count - 1 > 0xffffffff) throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
    final builder = BytesBuilder(copy: false);
    for (var index = 0; index < count; index++) {
      final plainLength = header.plaintextLength == 0 ? 0 : min(header.chunkSize, header.plaintextLength - index * header.chunkSize);
      final record = await _readExact(input, BitlockFormat.nonceLength + plainLength + BitlockFormat.tagLength);
      late final List<int> plaintext;
      try {
        plaintext = await decryptAead(record, SecretKey(dek),
            aad: _chunkAad(header.fileId, index, index == count - 1, parsed.mac));
      } on Object {
        throw const BitlockIntegrityException('Invalid password or BitLock data');
      }
      builder.add(plaintext);
    }
    if ((await input.read(1)).isNotEmpty) throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
    await input.close();
    inputOpen = false;
    return builder.takeBytes();
  } catch (error) {
    if (inputOpen) {
      try { await input.close(); } on Object { /* Continue cleanup after close errors. */ }
    }
    final integrityError = _asIntegrityError(error);
    if (integrityError != null) {
      if (integrityObserver != null) {
        try { await integrityObserver.onIntegrityFailure(); } on Object { /* Preserve the generic integrity failure. */ }
      }
      throw integrityError;
    }
    rethrow;
  } finally {
    final dataKey = dek;
    if (dataKey != null) dataKey.fillRange(0, dataKey.length, 0);
  }
}

/// Rewrites a container with a new file name in its encrypted
/// metadata, producing the rewritten container at [outputPath].
///
/// The name lives only in the metadata record, which is AEAD-sealed
/// under the file's DEK with AAD bound to the file ID and header MAC.
/// Renaming therefore re-seals only that record (fresh nonce, same
/// DEK and AAD, same MIME type and creation time) and copies the
/// header bytes and every data-chunk byte verbatim — the data is
/// never decrypted or re-encrypted, the DEK does not change, and the
/// container format is untouched.
///
/// Failure behaviour matches [decryptFile]: plaintext is staged in
/// `<outputPath>.part` and installed only after the header, metadata,
/// the exact chunk region, and end-of-file have all been verified;
/// any failure deletes the `.part` file, leaves nothing at
/// [outputPath], and surfaces only the generic
/// [BitlockIntegrityException]. Throws [ArgumentError] when the
/// renamed metadata would exceed the format's metadata size limit.
Future<BitlockMetadata> renameContainer(
  String inputPath,
  String outputPath,
  String password, {
  required String newFilename,
  BitlockIntegrityObserver? integrityObserver,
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
    final opened = await _openContainer(input, password);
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
      final metadataNonce = secureRandomBytes(BitlockFormat.nonceLength);
      final metadataRecord = await encryptAead(
        metadataPlaintext,
        SecretKey(dek),
        metadataNonce,
        aad: _metaAad(header.fileId, parsed.mac),
      );

      await File(partPath).create(exclusive: true);
      ownsPart = true;
      outputStarted = true;
      output = await File(partPath).open(mode: FileMode.writeOnly);
      await output.writeFrom([...parsed.prefix, ...parsed.mac]);
      await output.writeFrom(metadataRecord);
      // Copy the data-chunk region verbatim: exactly the chunk
      // records, nothing more, then require end-of-file so trailing
      // data is rejected exactly as in decryptFile.
      var remaining = header.plaintextLength +
          header.chunkCount *
              (BitlockFormat.nonceLength + BitlockFormat.tagLength);
      while (remaining > 0) {
        final step = min(remaining, 64 * 1024);
        final block = await _readExact(input, step);
        await output.writeFrom(block);
        remaining -= step;
      }
      if ((await input.read(1)).isNotEmpty) {
        throw const BitlockIntegrityException(
            'Invalid or unauthenticated BitLock data');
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
        /* Continue cleanup after close errors. */
      }
    }
    if (inputOpen) {
      try {
        await input.close();
      } on Object {
        /* Continue cleanup after close errors. */
      }
    }
    final part = File(partPath);
    if (ownsPart) {
      try {
        if (await part.exists()) await part.delete();
      } on Object {
        /* Preserve the original failure. */
      }
    }
    if (error is ArgumentError && !outputStarted) {
      // A caller error (oversized metadata), reported before any
      // output existed; not an integrity failure.
      rethrow;
    }
    final integrityError = _asIntegrityError(error);
    if (integrityError != null) {
      if (integrityObserver != null) {
        try {
          await integrityObserver.onIntegrityFailure();
        } on Object {
          /* Preserve the generic integrity failure. */
        }
      }
      throw integrityError;
    }
    rethrow;
  } finally {
    final dataKey = dek;
    if (dataKey != null) dataKey.fillRange(0, dataKey.length, 0);
  }
}

int _metadataRecordLength(RandomAccessFile input, BitlockHeader header) {
  final length = input.lengthSync() - input.positionSync() - header.plaintextLength -
      header.chunkCount * (BitlockFormat.nonceLength + BitlockFormat.tagLength);
  if (length < BitlockFormat.metadataRecordOverhead || length > 4096 + BitlockFormat.metadataRecordOverhead) {
    throw const BitlockIntegrityException('Invalid or unauthenticated BitLock data');
  }
  return length;
}
