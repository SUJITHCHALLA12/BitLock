import 'package:flutter/services.dart';

/// Receives BitLock share deep links (`bitlock://share/<token>`)
/// from the platform side.
///
/// The Android intent filter for the scheme already exists in the
/// manifest; this service is the Dart half of the `bitlock/deep_links`
/// method channel hosted by `MainActivity`. It validates the link
/// shape before anything is routed: exactly the `bitlock` scheme,
/// the `share` host, and a single non-empty token segment. A valid
/// shape proves nothing about authorization — redemption still goes
/// through the Received screen, where the credential must
/// authenticate the share package, and opening a link never grants
/// access by itself.
class DeepLinkService {
  /// Creates the service over the platform channel.
  const DeepLinkService();

  static const MethodChannel _channel = MethodChannel('bitlock/deep_links');

  /// The link the app was launched with, or null when it was not
  /// launched from a share link (or the platform side is absent, as
  /// in widget tests).
  Future<String?> initialLink() async {
    try {
      final String? link = await _channel.invokeMethod<String>(
        'getInitialLink',
      );
      return link != null && isShareLink(link) ? link : null;
    } on Object {
      return null;
    }
  }

  /// Registers [handler] for share links that arrive while the app
  /// is already running (warm links). Invalid shapes are dropped.
  void setLinkHandler(void Function(String link) handler) {
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onLink' && call.arguments is String) {
        final String link = call.arguments as String;
        if (isShareLink(link)) {
          handler(link);
        }
      }
    });
  }

  /// Whether [link] has the `bitlock://share/<token>` shape with a
  /// single non-empty token segment.
  static bool isShareLink(String link) {
    final Uri? uri = Uri.tryParse(link.trim());
    if (uri == null) {
      return false;
    }
    return uri.scheme == 'bitlock' &&
        uri.host == 'share' &&
        uri.pathSegments.length == 1 &&
        uri.pathSegments.single.isNotEmpty;
  }
}
