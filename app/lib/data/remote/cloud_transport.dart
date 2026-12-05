import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// The categories of cloud failure the UI can act on.
///
/// Messages carried by [CloudException] are deliberately generic:
/// they never contain access tokens, refresh tokens, the anon key,
/// share credentials, or response bodies that might echo request
/// data back.
enum CloudErrorKind {
  /// The build has no cloud configuration (dart-defines absent).
  notConfigured,

  /// The request never completed (connectivity, DNS, TLS).
  network,

  /// The session could not be established or refreshed.
  unauthorized,

  /// The requested object or share does not exist (or is no longer
  /// fetchable: expired, revoked, or a wrong share code).
  notFound,

  /// The object or row already exists.
  conflict,

  /// A local problem: no vault on this device, a malformed share
  /// code, or a downloaded object that failed its sanity checks.
  local,

  /// The server answered with an unexpected status or body.
  server,
}

/// A cloud-layer failure with a UI-safe message.
class CloudException implements Exception {
  /// Creates a cloud exception.
  const CloudException(this.kind, this.message);

  /// What went wrong, in broad terms.
  final CloudErrorKind kind;

  /// Generic, secret-free explanation.
  final String message;

  @override
  String toString() => 'CloudException($kind): $message';
}

/// One HTTP response: a status code and a body stream.
///
/// The body is a stream so large ciphertext downloads never have
/// to be held in memory.
class CloudHttpResponse {
  /// Creates a response wrapper.
  const CloudHttpResponse(this.statusCode, this.body);

  /// HTTP status code.
  final int statusCode;

  /// Response body bytes.
  final Stream<List<int>> body;

  /// Collects the whole body in memory. For small JSON responses
  /// only — never for ciphertext objects.
  Future<List<int>> readBytes() {
    final builder = BytesBuilder(copy: false);
    return body.forEach(builder.add).then((_) => builder.takeBytes());
  }

  /// Collects the body as UTF-8 text.
  Future<String> readText() async => utf8.decode(await readBytes());

  /// Collects the body as decoded JSON, or null when it is empty.
  Future<Object?> readJson() async {
    final text = await readText();
    if (text.trim().isEmpty) {
      return null;
    }
    return jsonDecode(text);
  }
}

/// The HTTP surface the Supabase REST client needs.
///
/// Abstracted so the client logic — auth, paths, payloads, error
/// mapping — is unit-testable against a fake transport with no
/// network and no platform channels (AGENTS.md testing rules).
abstract class CloudTransport {
  /// Sends one request. [body] is streamed (used for ciphertext
  /// uploads, with [contentLength] set); [bodyBytes] is for small
  /// JSON payloads. At most one of them is non-null.
  Future<CloudHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Stream<List<int>>? body,
    int? contentLength,
    List<int>? bodyBytes,
  });
}

/// [CloudTransport] over `package:http`.
class HttpCloudTransport implements CloudTransport {
  /// Creates a transport; [client] is injectable for completeness
  /// and defaults to a fresh `http.Client`.
  HttpCloudTransport([http.Client? client])
      : _client = client ?? http.Client();

  final http.Client _client;

  @override
  Future<CloudHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Stream<List<int>>? body,
    int? contentLength,
    List<int>? bodyBytes,
  }) async {
    final request = http.StreamedRequest(method, uri);
    request.headers.addAll(headers);
    if (contentLength != null) {
      request.contentLength = contentLength;
    }
    final responseFuture = _client.send(request);
    if (body != null) {
      await request.sink.addStream(body);
    } else if (bodyBytes != null) {
      request.sink.add(bodyBytes);
    }
    await request.sink.close();
    final streamed = await responseFuture;
    return CloudHttpResponse(streamed.statusCode, streamed.stream);
  }
}
