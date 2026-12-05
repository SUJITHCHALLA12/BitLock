import 'package:flutter/services.dart';

import 'share_link.dart';

/// Receives BitLock share deep links from the platform side:
/// `bitlock://share/<token>` and the https share landing URL.
///
/// The Android intent filters for both shapes already exist in the
/// manifest; this service is the Dart half of the `bitlock/deep_links`
/// method channel hosted by `MainActivity`. It validates the link
/// shape (via [ShareLinks]) before anything is routed. A valid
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

  /// Whether [link] is a full share link — the `bitlock://share/`
  /// deep link or the https landing URL carrying a value. The
  /// shape rules live in [ShareLinks] so every surface (deep
  /// links, the Received screen, redemption) agrees.
  static bool isShareLink(String link) => ShareLinks.isShareLink(link);
}
