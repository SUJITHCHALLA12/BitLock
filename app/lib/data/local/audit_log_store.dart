import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../features/audit/audit_log_screen.dart';

/// Append-only, hash-chained local audit log.
///
/// One JSON object per line: timestamp, event, detail, and the SHA-256
/// hash of the previous entry's hash plus this entry's fields. There is
/// deliberately no edit or delete API. Details store vault entry IDs,
/// never file names, so the log file itself holds no plaintext file
/// metadata; the vault store resolves IDs to names in memory after
/// unlock, for display only.
class AuditLogStore {
  /// Creates a store backed by [file] (created on first append).
  AuditLogStore(this.file);

  /// The JSON-lines file holding the log.
  final File file;

  static const String _genesis = 'bitlock-audit-v1-genesis';

  final List<AuditLogEntry> _entries = <AuditLogEntry>[];
  String _lastHash = _genesis;
  bool _chainValid = true;

  /// Whether the entries loaded by [load] form an unbroken hash chain.
  bool get chainValid => _chainValid;

  /// Loads and verifies the whole log from disk.
  Future<void> load() async {
    _entries.clear();
    _lastHash = _genesis;
    _chainValid = true;
    if (!await file.exists()) {
      return;
    }
    var previous = _genesis;
    for (final line in await file.readAsLines()) {
      if (line.trim().isEmpty) {
        continue;
      }
      try {
        final json = jsonDecode(line) as Map<String, dynamic>;
        final atIso = json['at'] as String;
        final event = json['event'] as String;
        final detail = json['detail'] as String;
        final hash = json['hash'] as String;
        if (_hashFor(previous, atIso, event, detail) != hash) {
          _chainValid = false;
        }
        previous = hash;
        _entries.add(
          AuditLogEntry(
            at: DateTime.parse(atIso).toLocal(),
            event: event,
            detail: detail,
          ),
        );
      } on Object {
        _chainValid = false;
      }
    }
    _lastHash = previous;
  }

  /// Appends one entry and flushes it to disk before returning.
  Future<void> append(String event, String detail) async {
    final now = DateTime.now();
    final atIso = now.toUtc().toIso8601String();
    final hash = _hashFor(_lastHash, atIso, event, detail);
    final line = jsonEncode(<String, String>{
      'at': atIso,
      'event': event,
      'detail': detail,
      'hash': hash,
    });
    await file.writeAsString('$line\n', mode: FileMode.append, flush: true);
    _lastHash = hash;
    _entries.add(AuditLogEntry(at: now, event: event, detail: detail));
  }

  /// All loaded entries, newest first, with details as stored.
  List<AuditLogEntry> entries() => _entries.reversed.toList(growable: false);

  /// Re-reads the file from disk and reports whether the chain verifies.
  Future<bool> verifyChain() async {
    final check = AuditLogStore(file);
    await check.load();
    return check._chainValid;
  }

  static String _hashFor(
    String previous,
    String atIso,
    String event,
    String detail,
  ) =>
      sha256.convert(utf8.encode('$previous|$atIso|$event|$detail')).toString();
}
