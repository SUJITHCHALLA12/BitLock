/// Build-time configuration for the optional cloud layer (Phase 4).
///
/// The Supabase project URL and anon key reach the app only as
/// `--dart-define` values (see `docs/supabase/SETUP.md`). Nothing is
/// committed to the repository, read from a file, or fetched from
/// the network. A build without the defines is a build without
/// cloud: [isConfigured] is false, every cloud feature shows its
/// not-configured state, and the rest of the app is untouched.
///
/// The anon key is a public client key by design — Row Level
/// Security in the database is the access boundary (schema.sql).
/// It is still only ever supplied at build time so that no
/// project-specific value is baked into the source tree.
class CloudConfig {
  /// Creates a cloud configuration.
  const CloudConfig({required this.url, required this.anonKey});

  /// Reads the configuration from the build's dart-defines.
  factory CloudConfig.fromEnvironment() {
    return const CloudConfig(
      url: String.fromEnvironment('SUPABASE_URL'),
      anonKey: String.fromEnvironment('SUPABASE_ANON_KEY'),
    );
  }

  /// Supabase project URL, e.g. `https://<ref>.supabase.co`.
  final String url;

  /// Supabase anon (public) API key.
  final String anonKey;

  /// Whether both values were supplied at build time.
  bool get isConfigured => url.isNotEmpty && anonKey.isNotEmpty;

  /// The project base URI, with any trailing slashes removed.
  Uri get baseUri {
    var trimmed = url;
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return Uri.parse(trimmed);
  }
}
