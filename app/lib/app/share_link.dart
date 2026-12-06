/// Building and parsing BitLock share references: the one place
/// that knows what a share link, a share code, and the share
/// message look like.
///
/// Why three shapes exist (owner report, 2026-12-05): a bare
/// `bitlock://share/<token>` sent through a messaging app arrives
/// as dead text — messaging apps only auto-linkify http(s) URLs,
/// and a recipient without BitLock installed gets nothing at all.
/// So the share output is now a *message*: an https link to the
/// share landing page, the plain code as text, and one instruction
/// line. The credential rides in the https link's URL *fragment*
/// (`#…`): browsers never send the fragment to the hosting server,
/// so the static page (and its host) never sees it — the page's
/// script reads it locally on the recipient's device. This is the
/// same trust shape as the `bitlock://` link itself, whose token
/// has always travelled in the link; no server ever receives it.
///
/// What the carried *value* is depends on the share kind
/// (DECISIONS #15): for a token share it is the share credential
/// itself; for a passcode share it is the grant id (a locator —
/// the passcode is still what opens the package); for a cloud
/// share it is the `<object-id>.<credential>` share code. Parsing
/// accepts every shape the app produces or a sender might paste
/// back; authorisation is never inferred from a parse — the
/// credential still has to authenticate the package at redemption.
abstract final class ShareLinks {
  /// Where the static share landing page is served (GitHub Pages,
  /// `docs/` folder of the BitLock repository — see
  /// `docs/share/index.html`).
  static const String landingBase =
      'https://sujithchalla12.github.io/BitLock/share/';

  /// The landing page host, for validation.
  static const String landingHost = 'sujithchalla12.github.io';

  /// The landing page path prefix, for validation.
  static const String landingPath = '/BitLock/share';

  /// The https landing link carrying [value] in its fragment.
  static String webLink(String value) => '$landingBase#$value';

  /// The in-app deep link carrying [value].
  static String appLink(String value) => 'bitlock://share/$value';

  /// The message a sender pastes or sends for a share whose
  /// carried value is [value]: the tappable https link, the plain
  /// code, and the instruction lines (including the direct-file
  /// path, for when the package itself is attached). For a
  /// passcode share ([passcodeProtected]) the message also says
  /// the passcode travels separately — without that line the
  /// recipient reasonably expects the code alone to open the
  /// package, and it cannot.
  static String shareMessage(String value, {bool passcodeProtected = false}) {
    final String passcodeLine = passcodeProtected
        ? '\nThis share is protected by a passcode — I will send '
            'it to you separately.'
        : '';
    return 'I shared a file with you through BitLock (it stays '
        'encrypted end to end).\n'
        'Link: ${webLink(value)}\n'
        'Code: $value\n'
        'Open BitLock → Received → enter the code, or tap the '
        'link. If I attached the .bitlock file itself, just open '
        'it with BitLock.$passcodeLine';
  }

  /// The message for a cloud share code: the recipient fetches the
  /// package with the code instead of receiving the file.
  static String cloudShareMessage(String code) {
    return 'I shared a file with you through BitLock (it stays '
        'encrypted end to end).\n'
        'Share code: $code\n'
        'Open BitLock → Received → "Fetch with a share code" → '
        'paste the code. The encrypted package downloads, then '
        'BitLock opens it on your device.';
  }

  /// Extracts the carried value from anything a user might paste
  /// or a link might deliver:
  ///
  /// * `bitlock://share/<value>`
  /// * the https landing URL, with the value in the fragment
  ///   (`…/share/#<value>`) or as the last path segment
  ///   (`…/share/<value>`)
  /// * a bare value on its own (a typed/pasted code)
  ///
  /// Returns null for anything else — including https links to
  /// any other host. A non-null result proves nothing about
  /// authorisation; it only identifies what to try.
  static String? valueFrom(String raw) {
    final String input = raw.trim();
    if (input.isEmpty || input.contains(' ') || input.contains('\n')) {
      return null;
    }
    if (!input.contains('://')) {
      // A bare code: one segment, no separators or delimiters.
      return _isValueShape(input) ? input : null;
    }
    final Uri? uri = Uri.tryParse(input);
    if (uri == null) {
      return null;
    }
    if (uri.scheme == 'bitlock') {
      if (uri.host != 'share' ||
          uri.pathSegments.length != 1 ||
          !_isValueShape(uri.pathSegments.single)) {
        return null;
      }
      return uri.pathSegments.single;
    }
    if (uri.scheme == 'https' && uri.host == landingHost) {
      if (uri.path != landingPath && uri.path != '$landingPath/') {
        // Tolerate exactly one trailing segment as the value
        // (…/share/<value>); anything deeper is not ours.
        if (!uri.path.startsWith('$landingPath/')) {
          return null;
        }
        final List<String> segments = uri.pathSegments;
        if (segments.length != 3 || segments[2].isEmpty) {
          return null;
        }
        return _isValueShape(segments[2]) ? segments[2] : null;
      }
      final String fragment = uri.fragment;
      if (fragment.isNotEmpty) {
        return _isValueShape(fragment) ? fragment : null;
      }
      return null;
    }
    return null;
  }

  /// Whether [raw] is a full share link — the `bitlock://` deep
  /// link or the https landing URL. Bare codes are *not* links;
  /// they are accepted by the Received screen's input check
  /// ([acceptsInput]) but never treated as platform deep links.
  static bool isShareLink(String raw) {
    final String input = raw.trim();
    if (!input.contains('://')) {
      return false;
    }
    return valueFrom(input) != null;
  }

  /// Whether [raw] is acceptable in the Received screen's link
  /// field: a full share link or a bare code. Syntax only — the
  /// credential still has to authenticate a package.
  static bool acceptsInput(String raw) => valueFrom(raw) != null;

  /// Whether [value] is a share grant id — the locator a passcode
  /// share's link carries (32 lowercase hex characters, the shape
  /// the share store's id generator produces). A grant id is never
  /// a credential: the passcode is what opens the package, so a
  /// recipient holding only this value must be asked for the
  /// passcode. Token credentials are 43-character base64url and
  /// never match this shape.
  static bool isGrantLocator(String value) =>
      RegExp(r'^[0-9a-f]{32}$').hasMatch(value);

  /// The shapes a carried value can take: a base64url token, a
  /// hex grant id, or a cloud share code (`<uuid>.<credential>`).
  /// One segment, URL-safe characters only.
  static bool _isValueShape(String value) {
    if (value.isEmpty || value.length > 512) {
      return false;
    }
    return RegExp(r'^[A-Za-z0-9._~-]+$').hasMatch(value);
  }
}
