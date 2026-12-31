import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/detached.dart';
import '../foundation/shared_result.dart';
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
  /// A set of [keys], of which it keeps the public part: a key that can
  /// sign only verifies here, and a shared secret ([HmacJwtKey]) is an
  /// [ArgumentError].
  JsonWebKeySet(List<JwtKey> keys)
    : keys = List<JwtKey>.unmodifiable(keys.map(_public));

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

  static JwtKey _public(JwtKey key) => switch (key) {
    RsaJwtKey() => key,
    Es256JwtKey() =>
      key.canSign ? Es256JwtKey(publicKey: key.publicKey, kid: key.kid) : key,
    // A copy that cannot be written to: the key itself holds a plain list.
    Ed25519JwtKey() => Ed25519JwtKey(
      publicKey: Uint8List.fromList(key.publicKey).asUnmodifiableView(),
      kid: key.kid,
    ),
    HmacJwtKey() => throw ArgumentError(
      'a key set holds public keys, not a shared secret',
      'keys',
    ),
  };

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
/// Keycloak, Cognito... Like firebase/php-jwt's `CachedKeySet` with
/// `JWT::decode` in Laravel.
///
/// ```dart
/// final verifier = JwksVerifier.firebase('my-project');
/// final claims = await verifier.verify(idToken); // JwtException otherwise
/// final uid = claims.subject;
/// ```
///
/// **Lifetime of the keys.** The set is fetched on first use and kept for
/// the rest of its `Cache-Control: max-age`, or else until its `Expires`,
/// less its age: its `Age`, or the time since its `Date` when that is more
/// ([defaultCacheFor] without `max-age` and `Expires`), a day at
/// most. `no-store`, `no-cache` and a `max-age` or `Expires` that cannot be
/// read give it the shortest life there is, [refetchInterval]: a provider
/// is not asked for every request. A token whose `kid` is not in the set
/// fetches it again, since providers rotate keys, a sixth of
/// [refetchInterval] after the last fetch at the earliest (10 seconds; never
/// under 5, unless [refetchInterval] is). A made-up id cannot be told from a
/// new one before the provider has answered, so the tries are spread evenly:
/// whatever ids arrive, a key is refused for 10 seconds and the time of a
/// fetch at most once the provider serves it, and the provider is asked 6
/// times a minute at most, by each isolate and application container: 12
/// while it holds no key, and more with a [refetchInterval] under a minute.
/// A key replaced under the `kid` it had is seen when the set's life is over,
/// or after [flush]. Time passes by the wall clock and by one that is never set
/// back, whichever shows more of it, so neither a clock set back nor a
/// suspended machine prolongs a life by itself.
///
/// **When a fetch fails**, the keys already held go on verifying for
/// [maxStale] past their time, whatever `must-revalidate` says, and a
/// warning is logged. The requests that need the first such fetch wait for
/// it, [fetchTimeout] at most; from then on, until one succeeds, fetches run
/// beside the requests, one per [refetchInterval], or as often as above for
/// a `kid` that is not among the keys held. With no key held,
/// [verify] throws [JwtKeysUnavailableException], at once after the first
/// failure, and a request that comes 5 seconds or more after a failure
/// starts the next fetch, whose keys are there for the requests after it.
/// So it does for a token whose `kid` is not among the keys held, as that
/// key may have been published since.
/// A set without a key to verify with is an answer, not a failure: the
/// provider withdrew its keys, and theirs are refused from then on; that is
/// logged, and asked again after 5 seconds.
///
/// **The fetch** is strict, since the key set decides whom the application
/// believes: https, no redirect followed, [fetchTimeout] (10 seconds) and
/// 512 KiB at most.
/// Only the keys of the set are used: a key or URL a token names in its own
/// header (`jwk`, `jku`, `x5c`, `x5u`) is ignored. So is what a provider
/// adds to a key beyond RFC 7517, such as the `issuer` in Microsoft Entra
/// ID's sets, which says whose tokens the key may sign: give the URL of one
/// tenant and its issuer, not the `common` endpoint of all of them.
///
/// **Applications.** Keep one verifier per provider, in a top-level `final`
/// or as a container singleton. The keys live in it, one copy for each
/// application container it is used under and each isolate: the fetch, its
/// `Http` client and the log are those of the container whose request asks,
/// and what one container fetched never verifies a token in another.
/// Concurrent verifications share one fetch, which runs outside the request
/// that started it (`runDetachedAsync`), without its scope.
final class JwksVerifier {
  /// A verifier for tokens signed with the keys at [uri], an https URL.
  /// [allowHttp] permits http, to any host: only for a provider reached
  /// over a network nobody else is on, as on the local machine.
  ///
  /// [issuers] holds the accepted `iss` values and [audience] is required
  /// in `aud`. Both must be given, because leaving one out is a decision:
  /// a provider signs the tokens of all its customers with the same keys,
  /// so without [audience] a token issued to any other application passes.
  /// `const {}` accepts every issuer and `null` every audience, for a
  /// provider whose tokens lack the claim; check another claim in
  /// [validate] then.
  ///
  /// [algorithms] are those a token may be signed with, out of RS256, ES256
  /// and EdDSA; keys of others are left out of the set. [requiredClaims]
  /// must be present ([JwtCodec.requiredClaims]). [validate] may refuse a
  /// token by throwing [JwtException], after every other check, and is
  /// awaited.
  ///
  /// [fetch] replaces the HTTP request, by default one through `Http`,
  /// which only code running in an application has. It answers for its own
  /// transport: https, redirects, and ending what it started when its answer
  /// is no longer waited for; the time and size limits still hold. [clock]
  /// is the time the claims are compared with and [elapsed] the time since
  /// some fixed moment, which never goes back; the life of the keys is
  /// measured with both. They are for tests.
  JwksVerifier(
    this.uri, {
    required Set<String> issuers,
    required this.audience,
    Set<JwtAlgorithm> algorithms = const <JwtAlgorithm>{
      JwtAlgorithm.rs256,
      JwtAlgorithm.es256,
      JwtAlgorithm.eddsa,
    },
    List<String> requiredClaims = const <String>['exp'],
    this.leeway = const Duration(seconds: 30),
    this.defaultCacheFor = const Duration(hours: 1),
    this.refetchInterval = const Duration(minutes: 1),
    this.maxStale = const Duration(days: 1),
    this.fetchTimeout = const Duration(seconds: 10),
    this.validate,
    bool allowHttp = false,
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
    Duration Function()? elapsed,
  }) : issuers = Set<String>.unmodifiable(issuers),
       algorithms = Set<JwtAlgorithm>.unmodifiable(algorithms),
       requiredClaims = List<String>.unmodifiable(requiredClaims),
       _customFetch = fetch,
       _clock = clock ?? _utcNow,
       _elapsed = elapsed ?? _sinceStart {
    // The messages leave the URL out: it may hold a key of the application.
    if (uri.host.isEmpty) {
      throw ArgumentError('must be an absolute URL with a host', 'uri');
    }
    if (!uri.isScheme('https') && !(allowHttp && uri.isScheme('http'))) {
      throw ArgumentError(
        'must be an https URL: over http, anybody on the way could replace '
            'the keys. allowHttp: true permits http for a provider on the '
            'local machine.',
        'uri',
      );
    }
    if (audience?.isEmpty ?? false) {
      throw ArgumentError('must not be empty', 'audience');
    }
    if (algorithms.isEmpty || algorithms.contains(JwtAlgorithm.hs256)) {
      throw ArgumentError(
        'must name one or more of rs256, es256 and eddsa',
        'algorithms',
      );
    }
    if (refetchInterval <= Duration.zero || refetchInterval > _maxCacheFor) {
      throw ArgumentError.value(
        refetchInterval,
        'refetchInterval',
        'must be positive, and no longer than the day keys are kept at most',
      );
    }
    if (maxStale.isNegative) {
      throw ArgumentError.value(maxStale, 'maxStale', 'must not be negative');
    }
    if (fetchTimeout <= Duration.zero) {
      throw ArgumentError.value(
        fetchTimeout,
        'fetchTimeout',
        'must be positive',
      );
    }
  }

  /// Firebase Authentication ID tokens of [projectId], as Firebase asks
  /// third-party libraries to verify them
  /// (https://firebase.google.com/docs/auth/admin/verify-id-tokens):
  /// RS256, a `kid` of Google's `securetoken` keys, `aud` the project
  /// itself, `iss` `https://securetoken.google.com/<projectId>`, `exp` in
  /// the future, `iat` and `auth_time` in the past, and `sub` a text that
  /// is not empty, of at most 128 characters. The times allow 30 seconds of
  /// clock skew.
  ///
  /// It asks Firebase nothing: a session revoked or a user disabled since
  /// the token was issued passes until `exp`. With Identity Platform
  /// tenants, the tenant is the claim `firebase.tenant`, which is left to
  /// the caller.
  factory JwksVerifier.firebase(
    String projectId, {
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
    Duration Function()? elapsed,
  }) {
    final now = clock ?? _utcNow;
    return JwksVerifier(
      firebaseKeysUri,
      issuers: <String>{'https://securetoken.google.com/$projectId'},
      audience: projectId,
      algorithms: const <JwtAlgorithm>{JwtAlgorithm.rs256},
      requiredClaims: const <String>['exp', 'iat', 'sub', 'auth_time'],
      leeway: _presetLeeway,
      fetch: fetch,
      clock: clock,
      elapsed: elapsed,
      validate: (claims) {
        if (claims.kid?.isEmpty ?? true) {
          throw const JwtException('The token names no key.');
        }
        _onlyAudience(claims, projectId);
        final sub = _textSubject(claims);
        if (sub.length > 128) {
          throw const JwtException('Invalid subject.');
        }
        // In seconds: multiplied into milliseconds, a large number would
        // wrap around into the past.
        final latest = now().add(_presetLeeway).millisecondsSinceEpoch / 1000;
        final authTime = claims['auth_time'];
        if (authTime is! num ||
            !authTime.isFinite ||
            authTime < 0 ||
            authTime > latest) {
          throw const JwtException('Invalid auth_time.');
        }
      },
    );
  }

  /// Google Sign-In ID tokens for the OAuth client [clientId]: RS256 with
  /// Google's OAuth 2.0 keys, `aud` the client id itself, `iss`
  /// `https://accounts.google.com` or `accounts.google.com`, `exp` and
  /// `iat` present, and `sub` a text that is not empty. The times allow 30
  /// seconds of clock skew. The other claims are left to the caller: `hd`
  /// (the Workspace domain), `azp`, `nonce`, and two that decide who gets
  /// in:
  ///
  /// - `email` belongs to the user only when `email_verified` is true; know
  ///   a user by `sub`, never by an `email` alone.
  /// - Tokens of service accounts pass too: Google signs them with the same
  ///   keys and issuer, for any `aud` the owner of the account asks for, so
  ///   anybody with a Google Cloud project can have one for [clientId]. To
  ///   let in only those who signed in to your client, check that `azp` is
  ///   one of your own client ids.
  factory JwksVerifier.google(
    String clientId, {
    Future<ClientResponse> Function(Uri uri)? fetch,
    DateTime Function()? clock,
    Duration Function()? elapsed,
  }) => JwksVerifier(
    googleKeysUri,
    issuers: const <String>{
      'https://accounts.google.com',
      'accounts.google.com',
    },
    audience: clientId,
    algorithms: const <JwtAlgorithm>{JwtAlgorithm.rs256},
    requiredClaims: const <String>['exp', 'iat', 'sub'],
    leeway: _presetLeeway,
    fetch: fetch,
    clock: clock,
    elapsed: elapsed,
    validate: (claims) {
      _onlyAudience(claims, clientId);
      _textSubject(claims);
    },
  );

  static const Duration _presetLeeway = Duration(seconds: 30);

  /// Refuses an `aud` that is a list, which the codec takes when it holds
  /// [audience]: the tokens of the presets are for one recipient.
  static void _onlyAudience(JwtClaims claims, String audience) {
    if (claims.audience != audience) {
      throw const JwtException('Invalid audience.');
    }
  }

  /// The `sub` of [claims], which [JwtClaims.subject] would also read from
  /// a number: these providers write a text.
  static String _textSubject(JwtClaims claims) {
    final sub = claims['sub'];
    if (sub is! String || sub.isEmpty) {
      throw const JwtException('Invalid subject.');
    }
    return sub;
  }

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

  /// The algorithms a token may be signed with.
  final Set<JwtAlgorithm> algorithms;

  /// Claims a token must carry.
  final List<String> requiredClaims;

  /// Clock skew tolerated for `exp`, `nbf` and `iat`.
  final Duration leeway;

  /// How long a set is kept when its response has neither `max-age` nor
  /// `Expires`.
  final Duration defaultCacheFor;

  /// The shortest time between two fetches while keys are held, and the
  /// shortest life of a set; a day at most. For a token whose `kid` is not
  /// among the keys held the time between two is a sixth of this, but not
  /// under 5 seconds, unless this is.
  final Duration refetchInterval;

  /// How long keys whose time is up go on verifying while no fetch
  /// succeeds. After it they are dropped and every token is refused: a key
  /// the provider has withdrawn does not stay trusted because its endpoint
  /// cannot be read.
  final Duration maxStale;

  /// How long a fetch may take in all.
  final Duration fetchTimeout;

  /// A last check of the verified claims, awaited; throws [JwtException] to
  /// refuse.
  final FutureOr<void> Function(JwtClaims claims)? validate;

  final Future<ClientResponse> Function(Uri uri)? _customFetch;
  final DateTime Function() _clock;
  final Duration Function() _elapsed;

  /// The keys of each application container; [flush] puts a new one here.
  Expando<_HeldKeys> _byContainer = Expando<_HeldKeys>();

  /// Those of code that runs outside any application.
  _HeldKeys _outside = _HeldKeys();

  /// How many fetches a verification waits for when [flush] is called
  /// during each.
  static const int _maxRounds = 3;
  static const int _maxSetBytes = 512 * 1024;
  static const Duration _coldRetry = Duration(seconds: 5);

  /// How many fetches per [refetchInterval] tokens with a `kid` that is not
  /// held can bring about.
  static const int _unknownKidTries = 6;
  static const Duration _maxCacheFor = Duration(days: 1);

  /// Well above any token that fits in a request header.
  static const int _maxTokenLength = 64 * 1024;

  /// The claims of [token] once its signature, times, issuer, audience and
  /// required claims are checked; throws [JwtException] otherwise, and
  /// [JwtKeysUnavailableException], which is one, when the provider's keys
  /// could not be loaded, so that nothing is known about the token.
  ///
  /// The key is the one of the set whose `kid` the token names and whose
  /// algorithm is the token's. A token without a `kid` is verified only
  /// when the set has a single key of its algorithm (OpenID Connect Core
  /// §10.1 requires a `kid` otherwise). Longer than 64 KiB, or with
  /// critical header extensions (`crit`, RFC 7515 §4.1.11) or an unencoded
  /// payload (`b64`, RFC 7797), it is refused.
  ///
  /// It says who signed the token and for whom, not what kind it is. Where
  /// one provider issues ID tokens and access tokens for the same audience,
  /// tell them apart by the claim or `typ` header the provider documents.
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
    if (!algorithms.any((a) => a.header == algorithm)) {
      throw const JwtException('Unsupported or missing alg header.');
    }
    if (header.containsKey('crit') ||
        (header.containsKey('b64') && header['b64'] != true)) {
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
    await validate?.call(claims);
    return claims;
  }

  /// Forgets the keys, in every application of this isolate: the next
  /// verification fetches them, and nothing of a fetch that is under way
  /// now is used, not even by the verifications waiting for it. The other
  /// isolates of a server keep theirs.
  ///
  /// For a key known to be withdrawn, from a command or an admin's action,
  /// and never on the path of a request: each call lets the next
  /// verification ask the provider at once, whatever [refetchInterval]
  /// says, and a verification during which it is called three times throws
  /// [JwtKeysUnavailableException].
  void flush() {
    _byContainer = Expando<_HeldKeys>();
    _outside = _HeldKeys();
  }

  /// The keys of the current container.
  _HeldKeys get _held {
    final container = Container.currentOrNull;
    return container == null
        ? _outside
        : _byContainer[container] ??= _HeldKeys();
  }

  /// The keys named [kid], or all of them for null.
  Future<List<JwtKey>> _keysFor(String? kid) async {
    for (var round = 0; round < _maxRounds; round++) {
      final held = _held;
      await _prepare(held, kid);
      if (!identical(held, _held)) {
        continue; // flushed meanwhile
      }
      final keys = _pick(held, kid);
      // Without the key, and without knowing whether it was published since
      // the set was read, nothing is known about the token.
      if (_current(held) == null || (keys.isEmpty && held.failing)) {
        break;
      }
      return keys;
    }
    throw JwtKeysUnavailableException(
      'The signing keys of ${uri.origin} could not be loaded.',
    );
  }

  /// Fetches the set when none is held, its time is up or it has no key
  /// [kid], as far as the limits allow. Never fails.
  Future<void> _prepare(_HeldKeys held, String? kid) async {
    if (_current(held) == null || _left(held) <= Duration.zero) {
      await _refreshUnlessDown(held);
    }
    if (_pick(held, kid).isEmpty) {
      await _refreshUnlessDown(held, unknownKid: true);
    }
  }

  /// [_refresh], which is waited for only when the last fetch succeeded:
  /// while the provider is down, each request would wait up to
  /// [fetchTimeout] for the next failure.
  Future<void> _refreshUnlessDown(
    _HeldKeys held, {
    bool unknownKid = false,
  }) async {
    final down = held.failing;
    final refresh = _refresh(held, unknownKid: unknownKid);
    if (down) {
      unawaited(refresh);
    } else {
      await refresh;
    }
  }

  List<JwtKey> _pick(_HeldKeys held, String? kid) {
    final set = _current(held);
    return kid == null
        ? set?.keys ?? const <JwtKey>[]
        : set?.withKid(kid) ?? const <JwtKey>[];
  }

  /// The set of [held], which is dropped once it is [maxStale] past its
  /// time.
  JsonWebKeySet? _current(_HeldKeys held) {
    if (held.set != null && _left(held) + maxStale <= Duration.zero) {
      held.set = null;
    }
    return held.set;
  }

  /// How long the set of [held] is still fresh; negative once it is not.
  Duration _left(_HeldKeys held) {
    final taken = held.takenAt;
    return taken == null ? Duration.zero : held.life - _since(taken);
  }

  _Moment get _now => (elapsed: _elapsed(), wall: _clock());

  /// The time since [moment], by the clock that shows more of it. The wall
  /// clock may be set back, and the one of [Stopwatch] may stand still
  /// while the machine is suspended; either alone would let keys live on
  /// whose time is up. Both at once still do: a wall clock set back by an
  /// hour hides an hour of sleep. One set forward ends lives early: that
  /// costs a fetch, and the keys held if the provider is down.
  Duration _since(_Moment moment) =>
      _longer(_elapsed() - moment.elapsed, _clock().difference(moment.wall));

  /// Fetches the set, or waits for the fetch under way; neither when the
  /// last one was too short ago. Never fails.
  Future<void> _refresh(_HeldKeys held, {required bool unknownKid}) async {
    if (held.inFlight == null) {
      final last = held.fetchedAt;
      // Without a key to verify with, there is more to gain from asking.
      // For an unknown kid the tries are spread, not counted: made-up ones
      // could use up a number of them at the start of each interval.
      final wait = _current(held)?.keys.isEmpty ?? true
          ? _coldRetry
          : unknownKid
          ? _longer(refetchInterval ~/ _unknownKidTries, _coldRetry)
          : refetchInterval;
      if (last != null &&
          _since(last) < (wait < refetchInterval ? wait : refetchInterval)) {
        return;
      }
    }
    // One fetch for every caller, whatever zone (request) started it.
    final pending = held.inFlight ??= SharedResult<void>(
      () => runDetachedAsync(() => _load(held), name: 'jwks').value,
    );
    await pending.done;
    if (identical(held.inFlight, pending)) {
      held.inFlight = null;
    }
  }

  /// Fetches the set into [held], which [flush] may have put aside
  /// meanwhile: then nobody reads it any more.
  Future<void> _load(_HeldKeys held) async {
    final started = _now;
    _Moment? ended;
    String? problem;
    try {
      final response = await (_customFetch ?? _httpGet)(uri)
          .timeout(fetchTimeout);
      if (response.status != 200) {
        problem =
            'it answered ${response.status}'
            '${response.status ~/ 100 == 3 ? _redirected : ''}';
      } else if (response.bodyBytes.length > _maxSetBytes) {
        problem = _tooLarge;
      } else {
        final all = JsonWebKeySet.parse(response.body).keys;
        ended = _now;
        // Counted from the request, as the answer may be as old, but never
        // so short that the next fetch would be too early.
        final life = _longer(
          _lifetimeOf(response) - _since(started),
          refetchInterval,
        );
        held
          ..set = JsonWebKeySet([
            for (final key in all)
              if (algorithms.contains(key.algorithm)) key,
          ])
          ..takenAt = ended
          ..life = life
          ..failing = false;
      }
    } on ConnectionException catch (error) {
      // Not its message, which holds the URL.
      problem = error.isTimeout
          ? _timedOut
          : 'the connection failed (name, network or TLS)';
    } on ResponseTooLargeException {
      problem = _tooLarge;
    } on TimeoutException {
      problem = _timedOut;
    } on FormatException {
      // Without the message, which quotes the document.
      problem = 'it is not a JSON Web Key Set';
    } on Object catch (error) {
      problem = _customFetch == null && Container.currentOrNull == null
          ? 'no application is active here, whose HTTP client would fetch it '
                '(call verify in a request, a job or a command, or inside '
                'app.run, or give the verifier a fetch: of its own)'
          : '${error.runtimeType}';
    }
    held.fetchedAt = ended ?? _now;
    final keys = _current(held)?.keys ?? const <JwtKey>[];
    if (problem != null) {
      held.failing = true;
      _warn(
        held,
        'could not be loaded: $problem. '
        '${keys.isEmpty ? _refusing : 'The keys held go on verifying for '
                  '${_shown(_left(held) + maxStale)}.'}',
      );
    } else if (keys.isEmpty) {
      _warn(held, 'has no key that verifies here. $_refusing');
    }
  }

  static const String _refusing = 'Its tokens are refused.';
  static const String _tooLarge = 'it is larger than $_maxSetBytes bytes';
  static const String _redirected =
      ' (a redirect is not followed: configure the final URL)';
  String get _timedOut =>
      'it did not answer within ${fetchTimeout.inMilliseconds} ms';

  static String _shown(Duration left) =>
      '${left.inHours} hours and ${left.inMinutes % 60} minutes';

  static Duration _longer(Duration a, Duration b) => a > b ? a : b;

  /// Logs through the container the fetch runs under. The provider is
  /// named by its origin: the path and query may hold a key of the
  /// application.
  void _warn(_HeldKeys held, String what) {
    if (!identical(held, _held)) {
      return; // flushed: this is not about the keys in use
    }
    final message = 'The JSON Web Key Set of ${uri.origin} $what';
    try {
      final logger = Container.currentOrNull?.tryMake<Logger>();
      if (logger == null) {
        stderr.writeln(message);
      } else {
        logger.warning(message);
      }
    } on Object catch (error) {
      // Nobody waits for the error of the fetch: the warning would be lost.
      stderr.writeln('$message (The logger failed too: ${error.runtimeType}.)');
    }
  }

  /// How long [response] may be kept from now on (RFC 9111 §4.2), before
  /// the shortest time is applied.
  Duration _lifetimeOf(ClientResponse response) {
    int? maxAge;
    for (final part
        in response.headers.all('cache-control').join(',').split(',')) {
      final [name, ...value] = part.trim().toLowerCase().split('=');
      switch (name.trimRight()) {
        case 'no-store' || 'no-cache':
          return Duration.zero;
        case 'max-age':
          // The first one counts; one that cannot be read is stale.
          maxAge ??= _seconds(value.join('=').trim().replaceAll('"', '')) ?? 0;
      }
    }
    final whole = maxAge == null
        ? _untilExpires(response) ?? defaultCacheFor
        : Duration(seconds: maxAge);
    final said =
        _seconds((response.header('age') ?? '').split(',').first.trim()) ?? 0;
    // A cache on the way may not say that the answer is old, but its Date
    // does (§4.2.3). One in the future says nothing.
    final date = _httpDate(response.header('date'));
    final age = _longer(
      Duration(seconds: said),
      date == null ? Duration.zero : _clock().difference(date),
    );
    final left = whole - age;
    return left > _maxCacheFor ? _maxCacheFor : left;
  }

  /// `Expires` less `Date` (RFC 9111 §4.2.1), or less the time here without
  /// a `Date` that can be read. Null without an `Expires`; one that is no
  /// date, such as `0`, is in the past (§5.3).
  Duration? _untilExpires(ClientResponse response) {
    final expires = response.header('expires');
    if (expires == null) {
      return null;
    }
    final until = _httpDate(expires);
    return until == null
        ? Duration.zero
        : until.difference(_httpDate(response.header('date')) ?? _clock());
  }

  static DateTime? _httpDate(String? text) {
    try {
      return text == null ? null : HttpDate.parse(text);
    } on Exception {
      return null;
    }
  }

  /// A number of seconds (RFC 9111 §1.2.2); null when [text] is not one.
  /// Held to ten years, so that no [Duration] overflows.
  static int? _seconds(String text) {
    if (!_digits.hasMatch(text)) {
      return null;
    }
    const most = 10 * 365 * 24 * 60 * 60;
    final seconds = int.tryParse(text) ?? most;
    return seconds > most ? most : seconds;
  }

  static final RegExp _digits = RegExp(r'^[0-9]+$');

  Future<ClientResponse> _httpGet(Uri uri) =>
      Http.timeout(fetchTimeout)
          .maxResponseSize(_maxSetBytes)
          .withoutRedirecting()
          .acceptJson()
          .get(uri.toString());

  static DateTime _utcNow() => Clock.now().toUtc();

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static Duration _sinceStart() => _stopwatch.elapsed;
}

/// A moment by both clocks of a [JwksVerifier].
typedef _Moment = ({Duration elapsed, DateTime wall});

/// The keys a [JwksVerifier] holds for one application container.
final class _HeldKeys {
  JsonWebKeySet? set;

  /// When [set] was read, and how long it is fresh from then on.
  _Moment? takenAt;
  Duration life = Duration.zero;

  /// When the last fetch ended, well or not.
  _Moment? fetchedAt;

  /// Whether the last fetch failed.
  bool failing = false;
  SharedResult<void>? inFlight;
}
