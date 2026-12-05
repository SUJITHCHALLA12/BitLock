import 'package:bitlock_core/bitlock_core.dart';
import 'package:flutter/services.dart';

/// Receives files handed to BitLock by other apps — a `.bitlock`
/// share package attached in WhatsApp/Telegram and opened with
/// BitLock, or a file sent via ACTION_SEND.
///
/// The platform half lives in `MainActivity`: the manifest
/// declares VIEW/SEND intent filters for `application/octet-stream`
/// (Android cannot filter reliably by the `.bitlock` extension for
/// content URIs), and the activity copies the incoming stream into
/// the app's cache directory and hands Dart the resulting path
/// over the `bitlock/incoming_files` channel. This service is the
/// Dart half. Screening happens here and again at redemption:
/// [looksLikeContainerHeader] is the same cheap structural screen
/// the cloud restore path applies (magic + version only) — it
/// exists so a random binary file BitLock was offered for is
/// refused politely instead of failing as a "wrong passcode".
/// Authentication is still the package's own, at redemption.
class IncomingFileService {
  /// Creates the service over the platform channel.
  const IncomingFileService();

  static const MethodChannel _channel = MethodChannel(
    'bitlock/incoming_files',
  );

  /// The file the app was launched with, or null when it was not
  /// launched from a file intent (or the platform side is absent,
  /// as in widget tests).
  Future<String?> initialFile() async {
    try {
      return await _channel.invokeMethod<String>('getInitialFile');
    } on Object {
      return null;
    }
  }

  /// Registers [handler] for files that arrive while the app is
  /// already running (warm intents).
  void setFileHandler(void Function(String path) handler) {
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onFile' && call.arguments is String) {
        handler(call.arguments as String);
      }
    });
  }

  /// Cheap structural screen for a would-be BitLock container:
  /// the first bytes must carry the container magic and the
  /// current format version. Proves shape only, never integrity —
  /// a forged header still fails authentication at redemption.
  static bool looksLikeContainerHeader(Uint8List head) {
    if (head.length < 5) {
      return false;
    }
    for (var i = 0; i < 4; i++) {
      if (head[i] != BitlockFormat.magic[i]) {
        return false;
      }
    }
    return head[4] == BitlockFormat.version;
  }
}
