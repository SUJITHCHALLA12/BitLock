import 'dart:convert';
import 'dart:io';

/// One anonymous Supabase session for this install.
///
/// The session belongs to the install's anonymous account
/// (DECISIONS #16): it authorises access to this install's own
/// ciphertext rows and objects, and to nothing else. It is not
/// vault material — the vault password and every key stay off the
/// network and out of this file. Whoever holds the refresh token
/// can fetch this install's ciphertext, never its plaintext.
class CloudSession {
  /// Creates a session.
  const CloudSession({
    required this.userId,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  /// Decodes a session from its persisted JSON form.
  factory CloudSession.fromJson(Map<String, dynamic> json) {
    return CloudSession(
      userId: json['userId'] as String,
      accessToken: json['accessToken'] as String,
      refreshToken: json['refreshToken'] as String,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        json['expiresAtMs'] as int,
        isUtc: true,
      ),
    );
  }

  /// The anonymous account's user id (also the backup folder name).
  final String userId;

  /// Short-lived bearer token for API calls.
  final String accessToken;

  /// Long-lived token used to refresh [accessToken]. Session
  /// credential only — see the class doc.
  final String refreshToken;

  /// When [accessToken] stops working.
  final DateTime expiresAt;

  /// Whether the access token is expired at [now], with a safety
  /// margin so a call never starts with a token about to lapse.
  bool isExpired(DateTime now) =>
      !now.isBefore(expiresAt.subtract(const Duration(seconds: 30)));

  /// The persisted JSON form.
  Map<String, Object> toJson() => <String, Object>{
        'userId': userId,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAtMs': expiresAt.millisecondsSinceEpoch,
      };
}

/// Persists the [CloudSession] as JSON in app-private storage.
///
/// Same pattern as the settings store: writes go through a temp
/// file renamed into place, and a missing or corrupt file loads as
/// "no session" — the client then signs in anonymously again,
/// which is always safe because the session gates ciphertext
/// access only.
class CloudSessionStore {
  /// Creates a store backed by [file].
  CloudSessionStore(this.file);

  /// The JSON file holding the session.
  final File file;

  /// Loads the persisted session, or null when there is none or it
  /// cannot be parsed.
  Future<CloudSession?> load() async {
    try {
      if (!await file.exists()) {
        return null;
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      return CloudSession.fromJson(decoded);
    } on Object {
      return null;
    }
  }

  /// Persists [session], replacing any previous one.
  Future<void> save(CloudSession session) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(session.toJson()), flush: true);
    await temp.rename(file.path);
  }

  /// Deletes any persisted session.
  Future<void> clear() async {
    if (await file.exists()) {
      await file.delete();
    }
  }
}
