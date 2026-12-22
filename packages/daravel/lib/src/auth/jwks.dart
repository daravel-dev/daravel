import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/shared_result.dart';
import '../foundation/url_redaction.dart';
import '../http/client.dart';
import '../logging/logger.dart';
import 'jwt.dart';

/// A JSON Web Key Set (RFC 7517 §5): the signature keys in it that Daravel
/// verifies with, RSA ([RsaJwtKey], RS256), EC P-256 ([Es256JwtKey],
/// ES256) and OKP Ed25519 ([Ed25519JwtKey], EdDSA).
///
/// Keys Daravel has no use for are skipped, not an error, because a
/// provider's set may list them: encryption keys (`use: enc`, `key_ops`
/// without `verify`), other algorithms and curves, symmetric (`oct`) keys,
/// RSA keys [RsaJwtKey] refuses (under 2048 bits, a small exponent) and
/// malformed entries. A private key in the set is read as its public key.
final class JsonWebKeySet {
  /// A set of [keys].
  JsonWebKeySet(List<JwtKey> keys) : keys = List<JwtKey>.unmodifiable(keys);

  /// The set in a JWKS document (`{"keys": [...]}`). Throws
  /// [FormatException] when [json] is not one.
  factory JsonWebKeySet.parse(String json) {
    final decoded = jsonDecode(json);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('A JWKS document is a JSON object.');
    }
    return JsonWebKeySet.fromJson(decoded);
  }

  /// The set in a decoded JWKS document.
  factory JsonWebKeySet.fromJson(Map<String, Object?> json) {
    final entries = json['keys'];
    if (entries is! List<Object?>) {
      throw const FormatException('A JWKS document has a "keys" array.');
    }
    if (entries.length > _maxEntries) {
      throw const FormatException(
        'A JWKS document has at most $_maxEntries keys.',
      );
    }
    return JsonWebKeySet(<JwtKey>[
      for (final entry in entries)
        if (entry is Map<String, Object?>) ?_key(entry),
    ]);
  }

  /// The signature keys, in the document's order.
  final List<JwtKey> keys;

  /// The keys whose `kid` is [kid]: RFC 7517 §4.5 lets keys of different
  /// types share one, and the token's algorithm tells them apart.
  List<JwtKey> withKid(String kid) => [
    for (final key in keys)
      if (key.kid == kid) key,
  ];

  /// Providers publish a handful; each one costs time to read.
  static const int _maxEntries = 100;

  static JwtKey? _key(Map<String, Object?> jwk) {
    final use = jwk['use'];
    final ops = jwk['key_ops'];
    if (use != null && use != 'sig') {
      return null;
    }
    if (ops != null && (ops is! List<Object?> || !ops.contains('verify'))) {
      return null;
    }
    final alg = jwk['alg'];
    final kid = jwk['kid'];
    if (kid is! String?) {
      return null;
    }
    try {
      switch (jwk['kty']) {
        case 'RSA' when alg == null || alg == 'RS256':
          return RsaJwtKey.fromJwk(jwk);
        case 'EC' when jwk['crv'] == 'P-256' && (alg == null || alg == 'ES256'):
          return Es256JwtKey.fromJwk({...jwk}..remove('d'));
        case 'OKP'
            when jwk['crv'] == 'Ed25519' &&
                (alg == null || alg == 'EdDSA' || alg == 'Ed25519'):
          final x = jwk['x'];
          if (x is! String) {
            return null;
          }
          final publicKey = base64Url.decode(base64Url.normalize(x));
          if (publicKey.length != 32) {
            return null;
          }
          return Ed25519JwtKey(publicKey: publicKey, kid: kid);
        default:
          return null;
      }
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
}

/// Verifies JWTs signed by an identity provider with the keys it publishes
/// at [uri], a JWKS endpoint: Firebase Authentication and Google Sign-In
/// ([JwksVerifier.firebase], [JwksVerifier.google]), Auth0, Okta,
/// Keycloak, Cognito, Microsoft Entra ID... Like firebase/php-jwt's
/// `CachedKeySet` with `JWT::decode` in Laravel.
///
/// ```dart
/// final verifier = JwksVerifier.firebase('my-project');
/// final claims = await verifier.verify(idToken); // JwtException otherwise
/// final uid = claims.subject;
/// ```
///
/// The set is fetched on first use and kept for its response's
/// `Cache-Control: max-age` ([defaultCacheFor] without one), held between
/// [refetchInterval] and a day. A token whose `kid` is not in the set
/// fetches it again, since providers rotate keys, but at most once per
/// [refetchInterval], so tokens with made-up ids cannot turn every request
/// into a fetch. Concurrent verifications share one fetch.
///
/// When a fetch fails, the keys already held go on verifying for
/// [maxStale] past their time, a warning is logged, and the fetch is tried
/// again every [refetchInterval], without a request waiting for it. With no
/// key held every token is refused, and the next fetch is 5 seconds later.
///
/// The key set decides whom the application believes, so the fetch is
/// strict: https, no redirect followed, 10 seconds and 512 KiB at most. Only
/// the keys of the set are used: a key or URL a token names in its own
/// header (`jwk`, `jku`, `x5c`, `x5u`) is ignored.
///
/// Keep one verifier per provider (a container singleton): the set lives
/// in the instance, one copy per isolate.
final class JwksVerifier {
  /// A verifier for tokens signed with the keys at [uri], an https URL
  /// ([allowHttp] permits http, for a provider on the local machine).
  ///
  /// [issuers] holds the accepted `iss` values and [audience] is required
  /// in `aud`. Both must be given, because leaving one out is a decision:
  /// a provider signs the tokens of all its customers with the same keys,
  /// so without [audience] a token issued to any other application passes.
  /// `const {}` accepts every issuer and `null` every audience, for a
  /// provider whose tokens lack the claim; check another claim in
  /// [validate] then.
  ///
  /// [requiredClaims] must be present ([JwtCodec.requiredClaims]);
  /// [validate] may refuse a token with [JwtException] after every other
  /// check. [fetch] replaces the HTTP request (by default one through
  /// `Http`) and [clock] the time, both for tests.
  JwksVerifier(
    this.uri, {
    required Set<String> issuers,
    required this.audience,
    List<String> requiredClaims = const <String>['exp'],
    this.leeway = const Duration(seconds: 30),
    this.defaultCacheFor = const Duration(hours: 1),
    this.refetchInterval = const Duration(minutes: 1),
    this.maxStale = const Duration(days: 1),
    this.validate,
    bool allowHttp = false,
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
  }) : issuers = Set<String>.unmodifiable(issuers),
       requiredClaims = List<String>.unmodifiable(requiredClaims),
       _fetch = fetch ?? _httpGet,
       _clock = clock ?? _utcNow {
    if (uri.host.isEmpty ||
        !(uri.isScheme('https') || (allowHttp && uri.isScheme('http')))) {
      throw ArgumentError(
        'A key set is fetched over https, got ${redactUrl('$uri')}: over '
            'http, anybody on the way could replace the keys. allowHttp: '
            'true permits it for a provider on the local machine.',
        'uri',
      );
    }
    if (audience?.isEmpty ?? false) {
      throw ArgumentError('must not be empty', 'audience');
    }
    if (refetchInterval <= Duration.zero) {
      throw ArgumentError.value(
        refetchInterval,
        'refetchInterval',
        'must be positive',
      );
    }
    if (maxStale.isNegative) {
      throw ArgumentError.value(maxStale, 'maxStale', 'must not be negative');
    }
  }

  /// Firebase Authentication ID tokens of [projectId], with the checks of
  /// the Admin SDK's `verifyIdToken`: Google's `securetoken` keys, `aud`
  /// the project, `iss` `https://securetoken.google.com/<projectId>`,
  /// `exp` and `iat` present, `sub` a non-empty string of at most 128
  /// characters and `auth_time` not in the future.
  factory JwksVerifier.firebase(
    String projectId, {
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
  }) {
    final now = clock ?? _utcNow;
    return JwksVerifier(
      firebaseKeysUri,
      issuers: <String>{'https://securetoken.google.com/$projectId'},
      audience: projectId,
      requiredClaims: const <String>['exp', 'iat', 'sub', 'auth_time'],
      fetch: fetch,
      clock: clock,
      validate: (claims) {
        final sub = claims['sub'];
        if (sub is! String || sub.isEmpty || sub.length > 128) {
          throw const JwtException('Invalid subject.');
        }
        final authTime = claims['auth_time'];
        if (authTime is! num ||
            authTime * 1000 >
                now().add(const Duration(seconds: 30)).millisecondsSinceEpoch) {
          throw const JwtException('Invalid auth_time.');
        }
      },
    );
  }

  /// Google Sign-In ID tokens for the OAuth client [clientId]: Google's
  /// OAuth 2.0 keys, `aud` the client id, `iss` `https://accounts.google.com`
  /// or `accounts.google.com`, `exp`, `iat` and `sub` present.
  factory JwksVerifier.google(
    String clientId, {
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
  }) => JwksVerifier(
    googleKeysUri,
    issuers: const <String>{
      'https://accounts.google.com',
      'accounts.google.com',
    },
    audience: clientId,
    requiredClaims: const <String>['exp', 'iat', 'sub'],
    fetch: fetch,
    clock: clock,
  );

  /// The keys that sign Firebase Authentication ID tokens.
  static final Uri firebaseKeysUri = Uri.https(
    'www.googleapis.com',
    '/service_accounts/v1/jwk/securetoken@system.gserviceaccount.com',
  );

  /// The keys that sign Google OAuth 2.0 / OpenID Connect ID tokens.
  static final Uri googleKeysUri = Uri.https(
    'www.googleapis.com',
    '/oauth2/v3/certs',
  );

  /// The JWKS endpoint.
  final Uri uri;

  /// Accepted `iss` values; empty accepts any, and a token without one.
  final Set<String> issuers;

  /// Required in `aud` when set.
  final String? audience;

  /// Claims a token must carry.
  final List<String> requiredClaims;

  /// Clock skew tolerated for `exp`, `nbf` and `iat`.
  final Duration leeway;

  /// How long a set is kept when its response has no `max-age`.
  final Duration defaultCacheFor;

  /// The shortest time between two fetches, while keys are held.
  final Duration refetchInterval;

  /// How long keys whose time is up go on verifying while no fetch
  /// succeeds. After it every token is refused: a key the provider has
  /// withdrawn does not stay trusted because its endpoint cannot be read.
  final Duration maxStale;

  /// A last check of the verified claims; throws [JwtException] to refuse.
  final void Function(JwtClaims claims)? validate;

  final Future<ClientResponse> Function(Uri uri) _fetch;
  final DateTime Function() _clock;

  JsonWebKeySet? _set;
  DateTime? _expiresAt;
  DateTime? _nextFetchAt;
  bool _failing = false;
  SharedResult<void>? _inFlight;

  static const Duration _fetchTimeout = Duration(seconds: 10);
  static const int _maxSetBytes = 512 * 1024;
  static const Duration _coldRetry = Duration(seconds: 5);
  static const Duration _maxCacheFor = Duration(days: 1);

  /// Well above any token that fits in a request header.
  static const int _maxTokenLength = 64 * 1024;

  /// The algorithms of the keys a [JsonWebKeySet] holds.
  static const Set<String> _algorithms = {'RS256', 'ES256', 'EdDSA'};

  /// The claims of [token] once its signature, times, issuer, audience and
  /// required claims are checked; throws [JwtException] otherwise, also when
  /// no key can be loaded.
  ///
  /// The key is the one of the set whose `kid` the token names and whose
  /// algorithm is the token's. A token without a `kid` is verified only
  /// when the set has a single key of its algorithm (OpenID Connect Core
  /// §10.1 requires a `kid` otherwise). Longer than 64 KiB, or with
  /// critical header extensions (`crit`, RFC 7515 §4.1.11), it is refused.
  Future<JwtClaims> verify(String token) async {
    if (token.length > _maxTokenLength) {
      throw const JwtException('The token is too long.');
    }
    final header = JwtCodec.decodeUnverified(token).header;
    final kid = header['kid'];
    if (kid is! String?) {
      throw const JwtException('Malformed token.');
    }
    final algorithm = header['alg'];
    // Before the keys, so that such a token fetches nothing.
    if (!_algorithms.contains(algorithm)) {
      throw const JwtException('Unsupported or missing alg header.');
    }
    if (header.containsKey('crit')) {
      throw const JwtException('Unsupported critical header.');
    }
    final keys = [
      for (final key in await _keysFor(kid))
        if (key.algorithm.header == algorithm) key,
    ];
    if (keys.isEmpty) {
      throw const JwtException('No key matches the token.');
    }
    if (kid == null && keys.length > 1) {
      throw const JwtException('The token names none of several keys.');
    }
    final claims = await JwtCodec(
      keys: keys,
      leeway: leeway,
      audience: audience,
      requiredClaims: requiredClaims,
      clock: _clock,
    ).verify(token);
    if (issuers.isNotEmpty && !issuers.contains(claims.issuer)) {
      throw const JwtException('Invalid issuer.');
    }
    validate?.call(claims);
    return claims;
  }

  /// Forgets the set, so the next verification fetches it.
  void flush() {
    _set = null;
    _expiresAt = null;
    _nextFetchAt = null;
    _failing = false;
  }

  /// The keys named [kid], or all of them for null; fetches the set when
  /// none is held, its time is up or it has no such key.
  Future<List<JwtKey>> _keysFor(String? kid) async {
    final expires = _expiresAt;
    if (_held == null) {
      await _refresh();
    } else if (!_clock().isBefore(expires!)) {
      final refresh = _refresh();
      if (_failing) {
        // The last fetch failed, perhaps after a long wait: do not make
        // every request wait for the next one too.
        unawaited(refresh);
      } else {
        await refresh;
      }
    }
    var keys = _pick(kid);
    if (keys.isEmpty) {
      await _refresh();
      keys = _pick(kid);
    }
    return keys;
  }

  List<JwtKey> _pick(String? kid) {
    final set = _held;
    if (set == null) {
      throw JwtException('The signing keys at $_shownUri could not be loaded.');
    }
    return kid == null ? set.keys : set.withKid(kid);
  }

  /// The set, unless it is more than [maxStale] past its time.
  JsonWebKeySet? get _held {
    final expires = _expiresAt;
    return expires == null || _clock().difference(expires) > maxStale
        ? null
        : _set;
  }

  /// Fetches the set, or waits for the fetch under way; neither when the
  /// last one was too short ago. Never fails.
  Future<void> _refresh() async {
    final next = _nextFetchAt;
    if (_inFlight == null && next != null && _clock().isBefore(next)) {
      return;
    }
    // One fetch for every caller, whatever zone (request) started it.
    final pending = _inFlight ??= SharedResult<void>(_load);
    await pending.done;
    if (identical(_inFlight, pending)) {
      _inFlight = null;
    }
  }

  Future<void> _load() async {
    _nextFetchAt = _clock().add(refetchInterval);
    try {
      final response = await _fetch(uri).timeout(_fetchTimeout);
      if (response.status != 200) {
        final redirect = response.status ~/ 100 == 3
            ? ' (a redirect is not followed: configure the final URL)'
            : '';
        return _failed('it answered ${response.status}$redirect');
      }
      if (response.body.length > _maxSetBytes) {
        return _failed('it is larger than $_maxSetBytes bytes');
      }
      _set = JsonWebKeySet.parse(response.body);
      _expiresAt = _clock().add(_cacheFor(response.header('cache-control')));
      _failing = false;
    } on ConnectionException catch (error) {
      // The message holds the URL as redactUrl shows it.
      _failed(error.message.replaceAll(redactUrl('$uri'), _shownUri));
    } on ResponseTooLargeException {
      _failed('it is larger than $_maxSetBytes bytes');
    } on TimeoutException {
      _failed('it did not answer within ${_fetchTimeout.inSeconds} seconds');
    } on FormatException {
      // Without the message, which quotes the document.
      _failed('it is not a JSON Web Key Set');
    } on Object catch (error) {
      _failed('${error.runtimeType}');
    }
  }

  void _failed(String reason) {
    _failing = true;
    final held = _held != null;
    if (!held && refetchInterval > _coldRetry) {
      _nextFetchAt = _clock().add(_coldRetry);
    }
    final message =
        'The JSON Web Key Set at $_shownUri could not be loaded: $reason. '
        '${held ? 'The keys held go on verifying until '
                  '${_expiresAt!.add(maxStale).toIso8601String()}.' //
                  : 'Its tokens are refused.'}';
    final logger = Container.currentOrNull?.tryMake<Logger>();
    if (logger == null) {
      stderr.writeln(message);
    } else {
      logger.warning(message);
    }
  }

  /// [uri] for messages, without its user info and query, which may hold a
  /// key of the application.
  String get _shownUri => '${uri.origin}${uri.path}';

  static final RegExp _maxAge = RegExp(
    r'(?:^|[,\s])max-age="?(\d+)',
    caseSensitive: false,
  );

  Duration _cacheFor(String? cacheControl) {
    final digits = _maxAge.firstMatch(cacheControl ?? '')?.group(1);
    // Compared in seconds: a Duration of more would overflow.
    final seconds = digits == null
        ? null
        : int.tryParse(digits) ?? _maxCacheFor.inSeconds;
    final wanted = seconds == null
        ? defaultCacheFor
        : seconds > _maxCacheFor.inSeconds
        ? _maxCacheFor
        : Duration(seconds: seconds);
    if (wanted < refetchInterval) {
      return refetchInterval;
    }
    return wanted > _maxCacheFor ? _maxCacheFor : wanted;
  }

  static Future<ClientResponse> _httpGet(Uri uri) =>
      Http.timeout(_fetchTimeout)
          .maxResponseSize(_maxSetBytes)
          .withoutRedirecting()
          .acceptJson()
          .get(uri.toString());

  static DateTime _utcNow() => Clock.now().toUtc();
}
