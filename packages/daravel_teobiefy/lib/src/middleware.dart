import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'crypto.dart';
import 'sessions.dart';
import 'setup.dart';
import 'zstd_encoder.dart';

/// `teobiefy`: teobiefy's v1 payload encryption, as a Laravel API
/// implements it, so that API's web and mobile clients talk to Daravel
/// unchanged.
///
/// - A request body with `data_enc` and `nonce` is decrypted with the
///   session's `rx` key (ChaCha20-Poly1305 IETF) and its JSON object merged
///   into the input, `data_enc` and `nonce` removed.
/// - The `data` of a JSON response is encrypted with the session's `tx`:
///   `json_encode`d, zstd-compressed (or framed by
///   `withTeobiefy(zstdEncoder:)`), base64 (unless
///   `LIBSODIUM_PAYLOAD_V2_ENABLED`, which sets `enc_v: 2` and skips it),
///   then sealed into `data_enc` + `nonce`.
/// - Without a session (`X-Session-Id`) and without the legacy key, the
///   answer is `409` with `type: SESSION_KEY_REQUIRED`, never plain data;
///   a body that does not decrypt is `406 Invalid payload`.
/// - For a session id the store does not know (expired, say) that `409`
///   comes before the handler of a request that may change something (any
///   method but `GET`, `HEAD` and `OPTIONS`) on a route whose answers are
///   encrypted, so a client that shakes hands and repeats it has its work
///   done once. A client that sends no id has its request run as long as it
///   has no body, and gets the `409` when there is `data` to encrypt.
/// - While the cache of the sessions cannot be read, a request with a
///   session is `503` before its handler runs: its keys are still good, so
///   the client keeps them and may send the request again.
///
/// Put it on the routes whose payloads are encrypted, as the Laravel
/// application lists them; not on the handshake (`Teobiefy.handshake`).
/// [encryptResponse] leaves the answers of chosen routes in clear while
/// their requests are still decrypted.
final class TeobiefyMiddleware implements Middleware {
  /// Applies the client's Teobiefy session to requests and responses;
  /// [encryptResponse] chooses the routes whose answers are encrypted.
  const TeobiefyMiddleware({this.encryptResponse});

  /// Whether the answer to a request is encrypted; null, the default,
  /// encrypts every one, as before this option existed.
  ///
  /// Asked after the handler has answered, so `request.route` is known
  /// also where this is global middleware, and only for a request that is
  /// not a handshake ([Teobiefy.handshakeAttribute] stays in clear
  /// whatever this says). For a request that may change something, with a
  /// session id the store does not know, it is asked before the handler too:
  /// true is the `409` at once. Global middleware does not ask then, as the
  /// route is not known yet, and an exception then is ignored.
  ///
  /// When it returns false the answer leaves as the handler wrote it, `data`
  /// in clear, also to a client without a session. Requests are decrypted
  /// and checked as on any other route either way: the body is opened with
  /// the session's `rx` key, a replay or a body that does not open is `406`,
  /// and a body from a client without a key is `409`.
  ///
  /// [Teobiefy.routeIs] matches the route name as Laravel's
  /// `$request->routeIs()` does. An allowlist of the routes that encrypt,
  /// as the Laravel application keeps it:
  ///
  /// ```dart
  /// TeobiefyMiddleware(
  ///   encryptResponse: (request) =>
  ///       Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
  /// )
  /// ```
  ///
  /// leaves every other route in clear, a route without a name or added
  /// later included; a denylist of the routes that answer in clear,
  /// `!Teobiefy.routeIs(request, const ['posts.index'])`, keeps them
  /// encrypted. Decide on the route (its name, or its template
  /// `request.route?.path`), not on `request.path`: `/api/posts/7/` and
  /// `/api//posts/7` reach the route of `/api/posts/7` too. An exception
  /// thrown here reaches the exception handler like one from the handler,
  /// so the answer is an error, not clear data.
  final bool Function(Request request)? encryptResponse;

  /// Equal when [encryptResponse] is the same function (or both are null),
  /// so a route runs equal instances once and `withoutMiddleware` names
  /// them, `const TeobiefyMiddleware()` the `teobiefy` alias without one.
  @override
  bool operator ==(Object other) =>
      other is TeobiefyMiddleware && other.encryptResponse == encryptResponse;

  @override
  int get hashCode => Object.hash(TeobiefyMiddleware, encryptResponse);

  @override
  Future<Response> handle(Request request, Next next) async {
    final service = Teobiefy.service;
    // An empty header is no session, like a missing one.
    final presented = request.header(TeobiefySessions.header);
    final sessionId = presented == null || presented.isEmpty ? null : presented;
    SessionKeys? keys;
    var looked = false;
    Future<SessionKeys?> session() async {
      if (!looked) {
        looked = true;
        keys = await service.sessions.find(sessionId);
      }
      return keys;
    }

    // The key of a request or response: the session's, else the legacy key
    // for a client that presents no session at all. A client that presents
    // an id the store does not know (expired, another server) gets 409
    // and handshakes again; the legacy key would only have given it a 406
    // it cannot act on. Null means 409.
    Future<Uint8List?> keyFor(Uint8List Function(SessionKeys keys) pick) async {
      final found = await session();
      if (found != null) {
        return pick(found);
      }
      return sessionId == null ? service.legacyKey : null;
    }

    if (sessionId != null) {
      // Before the handler, for a request without a body too: a cache that
      // cannot be read is then a 503 for a request that did not run, which
      // the client may send again. The answer uses the same look-up.
      await session();
    }

    final body = await request.body();
    if (body is Map<Object?, Object?> && body['data_enc'] != null) {
      final key = await keyFor((keys) => keys.rx);
      if (key == null) {
        return Teobiefy.sessionKeyRequired();
      }
      try {
        final nonce = TeobiefyCrypto.strictBase64(body['nonce']);
        final sealed = TeobiefyCrypto.strictBase64(body['data_enc']);
        if (nonce == null || sealed == null) {
          throw const FormatException('data_enc or nonce is not base64.');
        }
        final payload = jsonDecode(
          utf8.decode(await TeobiefyCrypto.open(sealed, key, nonce)),
        );
        if (payload is! Map<String, Object?>) {
          throw const FormatException('The payload is not a JSON object.');
        }
        // Only after the tag checked out, so a forged body cannot burn a
        // nonce; a body seen before is a replay, whatever it decrypts to.
        if (!await service.sessions.useNonce(
          keys == null ? 'legacy' : sessionId!,
          nonce,
        )) {
          throw const FormatException('The nonce was already used.');
        }
        // As the Laravel application: clear keys beside data_enc are merged
        // (the payload wins). With LIBSODIUM_STRICT_PAYLOAD only the payload
        // reaches the handler, so a client cannot slip a clear field past
        // the encryption.
        // The clear fields as the input transformers left them; the payload
        // as it decrypted (Laravel merges it after TrimStrings).
        final clear = service.config.strictPayload
            ? const <String, Object?>{}
            : await request.bodyInput();
        final input = {...clear, ...payload}
          ..removeWhere((k, _) => k == 'nonce' || k == 'data_enc');
        request.replace(input);
        IdempotentMiddleware.compareBody(request, input);
      } on ServiceUnavailableHttpException {
        rethrow; // Whether the body is a replay is not known.
      } on Object catch (error) {
        Log.warning('Teobiefy: invalid payload: $error');
        return Teobiefy.invalidPayload();
      }
    } else if (body is Map<Object?, Object?> && body.isNotEmpty) {
      // A clear body where an encrypted one belongs, from a client with no
      // key to answer with: refused here, before the handler runs on it.
      // The 409 used to come only after the handler had done its work.
      if (await keyFor((keys) => keys.rx) == null) {
        return Teobiefy.sessionKeyRequired();
      }
      if (service.config.strictPayload) {
        // The client holds a key and still sent clear data.
        Log.warning('Teobiefy: a clear body from a client with a session.');
        return Teobiefy.invalidPayload();
      }
    }

    if (!const {'GET', 'HEAD', 'OPTIONS'}.contains(request.method) &&
        sessionId != null &&
        await session() == null &&
        _willSeal(request)) {
      // The client shakes hands on a 409 and sends the request again: after
      // the handler it would do its work twice. One that sends no id may
      // not know the handshake, and an answer without data is all it needs.
      return Teobiefy.sessionKeyRequired();
    }

    final response = await next(request);
    if (request.attributes[Teobiefy.handshakeAttribute] == true) {
      // The client has no key before its handshake.
      return response;
    }
    if (encryptResponse case final encrypts? when !encrypts(request)) {
      // The application chose this route's answer to stay in clear.
      return response;
    }
    return _encrypt(response, () => keyFor((keys) => keys.tx), service);
  }

  /// Whether the answer to [request] will be sealed, as far as its route and
  /// the settings tell before the handler. False where they do not: the
  /// answer decides then.
  bool _willSeal(Request request) {
    if (request.route == null ||
        request.attributes[Teobiefy.handshakeAttribute] == true) {
      // Global middleware runs before the route is known.
      return false;
    }
    final encrypts = encryptResponse;
    if (encrypts == null) {
      return true;
    }
    try {
      return encrypts(request);
    } on Object {
      // It may need what the handler sets. It is asked again afterwards, and
      // an error it throws then is the answer.
      return false;
    }
  }

  static Future<Response> _encrypt(
    Response response,
    Future<Uint8List?> Function() keyFor,
    TeobiefyService service,
  ) async {
    if (!(response.headers.first('content-type') ?? '').contains('json')) {
      return response;
    }
    // Read once (a stream body cannot be read twice), answered as read when
    // there is nothing to encrypt.
    final raw = await response.bodyBytes();
    Response unchanged() => Response(
      status: response.status,
      headers: response.headers,
      body: BytesBody(raw),
    );
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(raw));
    } on FormatException {
      return unchanged();
    }
    if (json is! Map<String, Object?> || !json.containsKey('data')) {
      return unchanged();
    }
    final key = await keyFor();
    if (key == null) {
      return Teobiefy.sessionKeyRequired();
    }
    final v2 = service.config.payloadV2;
    final framed = await teobiefyZstdEncode(
      service,
      service.zstdEncoder,
      utf8.encode(jsonEncode(json['data'])),
      fallback: teobiefyBuiltInFrame(stored: service.config.zstdStored),
    );
    final message = v2 ? framed : utf8.encode(base64.encode(framed));
    final nonce = TeobiefyCrypto.nonce();
    final sealed = await TeobiefyCrypto.seal(message, key, nonce);
    final encrypted = <String, Object?>{
      for (final MapEntry(:key, :value) in json.entries)
        if (key != 'data') key: value,
      if (v2) 'enc_v': 2,
      'data_enc': base64.encode(sealed),
      'nonce': base64.encode(nonce),
    };
    return Response(
      status: response.status,
      headers: response.headers,
      body: BytesBody(Uint8List.fromList(utf8.encode(jsonEncode(encrypted)))),
    );
  }
}
