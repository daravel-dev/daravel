import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileSystemException;

import 'package:meta/meta.dart';

import '../database/orm/keys.dart';
import '../foundation/config.dart';
import '../foundation/config_validator.dart';
import '../foundation/container.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/hmac_keys.dart';
import '../http/middleware.dart';
import '../http/middleware_chain.dart';
import '../http/request.dart';
import '../http/response.dart';
import 'authorization.dart';
import 'contracts.dart';
import 'encryption.dart';
import 'jwt.dart';
import 'tokens.dart';

/// `AUTH_*` / `JWT_*` configuration (`config/auth.php` parity).
final class AuthConfig implements ConfigSection {
  /// Auth settings; usually from `.env` ([AuthConfig.fromEnv]).
  const AuthConfig({
    this.defaultGuard = 'token',
    this.tokenExpiration,
    this.tokenTable = 'personal_access_tokens',
    this.tokenPrefix = '',
    this.jwtSecret,
    this.jwtPreviousSecrets = const <String>[],
    this.jwtAlgorithm = .hs256,
    this.jwtTtl = const Duration(minutes: 60),
    this.jwtLeeway = const Duration(seconds: 30),
    this.jwtIssuer,
    this.jwtAudience,
    this.jwtPublicKey,
    this.jwtPrivateKey,
    this.jwtKid,
    this.jwtSubjectClass,
    this.jwtIssuerClaim,
    this.jwtRequiredClaims = const ['exp'],
  });

  static const ConfigException _rs256Guard = ConfigException(
    'JWT_ALGO=RS256 is for verifying tokens of an identity provider '
    '(JwksVerifier); the JWT guard signs its own tokens with HS256, '
    'EdDSA or ES256.',
  );

  /// `JWT_ALGO`; RS256, which only verifies, stops the boot as any other
  /// algorithm the guard cannot sign with.
  static JwtAlgorithm _guardAlgorithm(String value) {
    final algorithm = JwtAlgorithm.parse(value);
    return algorithm == .rs256 ? throw _rs256Guard : algorithm;
  }

  /// `AUTH_TOKEN_EXPIRATION`: 0 is no lifetime, as in Sanctum. Anything else
  /// that no token can outlive would let [TokenGuard.pruneExpired] delete them
  /// all: one below 0, and one past what a date holds. The most is about 950
  /// years, so that the date it asks for is one of every database.
  static Duration? _tokenExpiration(Env env) {
    const most = 500000000;
    final minutes = env.integer('AUTH_TOKEN_EXPIRATION', 0);
    if (minutes < 0 || minutes > most) {
      throw ConfigException(
        'AUTH_TOKEN_EXPIRATION must be a number of minutes from 1 to $most, or '
        '0 for tokens without a lifetime, got $minutes.',
      );
    }
    return minutes == 0 ? null : Duration(minutes: minutes);
  }

  /// The settings in `AUTH_*`, `JWT_*` and `SANCTUM_*`.
  factory AuthConfig.fromEnv(Env env) => AuthConfig(
    defaultGuard: env.string('AUTH_GUARD', 'token'),
    tokenExpiration: _tokenExpiration(env),
    tokenTable: env.string('AUTH_TOKEN_TABLE', 'personal_access_tokens'),
    tokenPrefix: env.string('SANCTUM_TOKEN_PREFIX', ''),
    jwtSecret: env.maybeString('JWT_SECRET'),
    jwtPreviousSecrets: _splitPreviousSecrets(
      env.maybeString('JWT_PREVIOUS_SECRETS'),
    ),
    jwtAlgorithm: _guardAlgorithm(env.string('JWT_ALGO', 'HS256')),
    jwtTtl: Duration(minutes: env.integer('JWT_TTL', 60)),
    jwtLeeway: Duration(seconds: env.integer('JWT_LEEWAY', 30)),
    jwtIssuer: env.maybeString('JWT_ISSUER'),
    jwtAudience: env.maybeString('JWT_AUDIENCE'),
    jwtPublicKey: env.maybeString('JWT_PUBLIC_KEY'),
    jwtPrivateKey: env.maybeString('JWT_PRIVATE_KEY'),
    jwtKid: env.maybeString('JWT_KID'),
    jwtSubjectClass: env.maybeString('JWT_SUBJECT_CLASS'),
    // tymon requires an iss; without JWT_ISSUER_CLAIM the application URL.
    jwtIssuerClaim:
        env.maybeString('JWT_ISSUER_CLAIM') ?? env.maybeString('APP_URL'),
    // Set but empty requires nothing; unset requires exp.
    jwtRequiredClaims: env.has('JWT_REQUIRED_CLAIMS')
        ? env.list('JWT_REQUIRED_CLAIMS')
        : const ['exp'],
  );

  /// The guard used when none is named (`AUTH_GUARD`, `token`).
  final String defaultGuard;

  /// Sanctum-style global token lifetime (`AUTH_TOKEN_EXPIRATION` minutes, 0
  /// for none).
  final Duration? tokenExpiration;

  /// The personal access tokens table, shared with Sanctum.
  final String tokenTable;

  /// Prefix for new token secrets (`SANCTUM_TOKEN_PREFIX`, as in Sanctum).
  final String tokenPrefix;

  /// HS256 secret; falls back to `APP_KEY` when unset.
  final String? jwtSecret;

  /// The HS256 secrets of before a rotation (`JWT_PREVIOUS_SECRETS`,
  /// comma separated, each written as `JWT_SECRET` is: text, or `base64:`
  /// and its bytes): they verify the tokens they signed and never sign,
  /// whether the guard signs with [jwtSecret] or with `APP_KEY`. An old
  /// `APP_KEY` listed as written (`base64:...`) gives the bytes the guard
  /// signed with. `APP_PREVIOUS_KEYS` is not read: a key kept there so
  /// that `Crypt` still decrypts does not verify tokens unless it is
  /// listed here too. Blank entries are kept, so that the position a boot
  /// warning names is the one in the variable, and skipped.
  final List<String> jwtPreviousSecrets;

  /// The entries of `JWT_PREVIOUS_SECRETS` ([value] as the environment
  /// holds it), trimmed, blank ones kept so that each keeps its position;
  /// none when [value] is null or blank.
  static List<String> _splitPreviousSecrets(String? value) =>
      value == null || value.trim().isEmpty
      ? const <String>[]
      : List<String>.unmodifiable(value.split(',').map((key) => key.trim()));

  /// The JWT signing algorithm (`JWT_ALGO`).
  final JwtAlgorithm jwtAlgorithm;

  /// How long a JWT is valid (`JWT_TTL`).
  final Duration jwtTtl;

  /// The clock skew allowed when checking a JWT.
  final Duration jwtLeeway;

  /// The `iss` claim written and required (`JWT_ISSUER`).
  final String? jwtIssuer;

  /// The `aud` claim written and required (`JWT_AUDIENCE`).
  final String? jwtAudience;

  /// The public key (`JWT_PUBLIC_KEY`): base64 Ed25519 for EdDSA; for
  /// ES256 a PEM `BEGIN PUBLIC KEY`, or `file://` and the path of one.
  final String? jwtPublicKey;

  /// The private key (`JWT_PRIVATE_KEY`): the base64 Ed25519 32-byte seed
  /// for EdDSA; for ES256 a PEM EC private key (SEC 1 or PKCS#8), or
  /// `file://` and the path of one.
  final String? jwtPrivateKey;

  /// The key id written in the JWT header.
  final String? jwtKid;

  /// The Laravel model class of the token's subject (`JWT_SUBJECT_CLASS`,
  /// e.g. `App\Models\User`), for tokens shared with tymon/jwt-auth and its
  /// `lock_subject`: issued tokens carry `prv` (the sha1 of this name),
  /// `nbf` and `iss`, and a token whose `prv` differs is refused.
  final String? jwtSubjectClass;

  /// The `iss` written into issued tokens but not checked
  /// (`JWT_ISSUER_CLAIM`, else `APP_URL`): tymon/jwt-auth writes the login
  /// URL and requires the claim without checking it. `JWT_ISSUER`, by contrast, is required
  /// to match on every token.
  final String? jwtIssuerClaim;

  /// Claims every JWT must carry (`JWT_REQUIRED_CLAIMS`, comma-separated;
  /// `exp` when unset, nothing when set empty): a token without one is
  /// refused like any invalid token. tymon/jwt-auth's `required_claims`
  /// also requires `exp` by default. The guard writes `exp`, `iat`, `sub`
  /// and `jti` into its own tokens, and `nbf` and `iss` when required.
  final List<String> jwtRequiredClaims;

  /// Claims the JWT guard writes into the tokens it issues, given these
  /// settings: a required claim outside them makes the guard's own tokens
  /// fail unless the application passes it to `issue(claims:)`.
  Set<String> get jwtIssuedClaims => {
    'exp',
    'iat',
    'sub',
    'jti',
    'nbf',
    'iss',
    if (jwtAudience != null) 'aud',
    if (jwtSubjectClass?.isNotEmpty ?? false) 'prv',
  };

  /// `JWT_REQUIRED_CLAIMS` problems: a name that is not a claim name
  /// stops the boot; a claim the guard does not write is a warning, and so
  /// is requiring nothing in production (a token without `exp` is then
  /// valid for ever).
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final auth = config.section<AuthConfig>();
    final name = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
    return [
      if (auth.jwtRequiredClaims.isEmpty &&
          config.section<AppConfig>().isProduction)
        const ConfigIssue(
          ConfigIssueLevel.warning,
          'JWT_REQUIRED_CLAIMS is empty in production: a JWT without exp '
          'never expires.',
        ),
      for (final claim in auth.jwtRequiredClaims)
        if (!name.hasMatch(claim))
          ConfigIssue(
            ConfigIssueLevel.error,
            'JWT_REQUIRED_CLAIMS: "$claim" is not a claim name '
            '(letters, digits, _ . : -, at most 64).',
          )
        else if (!auth.jwtIssuedClaims.contains(claim))
          ConfigIssue(
            ConfigIssueLevel.warning,
            'JWT_REQUIRED_CLAIMS: the JWT guard does not write "$claim" into '
            'its tokens; pass it to issue(claims:) or they are refused.',
          ),
    ];
  }

  @override
  String get key => 'auth';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'defaults': {'guard': defaultGuard},
    'tokens': {
      'expiration': tokenExpiration?.inMinutes,
      'table': tokenTable,
      'prefix': tokenPrefix,
    },
    'jwt': {
      'algorithm': jwtAlgorithm.header,
      'ttl': jwtTtl.inMinutes,
      'leeway': jwtLeeway.inSeconds,
      'issuer': jwtIssuer,
      'audience': jwtAudience,
      'kid': jwtKid,
      'subject_class': jwtSubjectClass,
      'issuer_claim': jwtIssuerClaim,
      'required_claims': jwtRequiredClaims,
    },
  };
}

/// Multi-guard authentication manager (Laravel `AuthManager`).
///
/// Guards are registered at boot (`withAuth`); every query goes through the
/// guard named explicitly, the one activated by `auth:a,b` middleware for
/// this request, or the configured default.
final class AuthManager {
  /// A manager of [config]'s guards; the app key signs HS256 tokens when
  /// no JWT secret is set.
  ///
  /// [onConfigWarning] is told, once per manager, about each entry of
  /// [AuthConfig.jwtPreviousSecrets] the JWT guards skip, by its position,
  /// never its value.
  AuthManager(
    this.config, {
    this._appKey,
    this.jwtDenylist,
    this._onConfigWarning,
  });

  /// The auth settings.
  final AuthConfig config;
  final String? _appKey;
  final void Function(String message)? _onConfigWarning;

  /// The HS256 keys of before a rotation, read and warned about once.
  List<JwtKey>? _previousHmacKeys;

  /// `APP_KEY` as written, which session guards sign with.
  String? get appKey => _appKey;

  /// The denylist of [jwt] guards that are not given one: shared by every
  /// isolate when the application builds it (`CacheJwtDenylist`).
  final JwtDenylist? jwtDenylist;
  final Map<String, Guard<Authenticatable>> _guards =
      <String, Guard<Authenticatable>>{};
  String? _defaultOverride;

  /// Default guard name (`AUTH_GUARD`, or [shouldUse]).
  String get defaultGuard => _defaultOverride ?? config.defaultGuard;

  /// The names of the registered guards.
  Iterable<String> get guardNames => _guards.keys;

  /// What is wrong when guards are registered and [defaultGuard] is none of
  /// them, for the log and `dartisan doctor`; null otherwise.
  @internal
  ({String title, String advice})? get missingDefaultGuard {
    final name = defaultGuard;
    if (_guards.isEmpty || hasGuard(name)) {
      return null;
    }
    final names = guardNames.toList();
    return (
      title: 'The default auth guard [$name] is not registered',
      advice:
          'Registered: ${names.join(', ')}. Unless a route names its guard '
          '(auth:${names.first}), Auth.user() fails there, and gates, '
          'dashboards and rate limits take a signed-in user for a guest. Set '
          'AUTH_GUARD to the guard they should ask (unset, it is token).',
    );
  }

  /// Whether a guard is registered as [name].
  bool hasGuard(String name) => _guards.containsKey(name);

  /// Registers a custom guard as [name], which must be the guard's own
  /// [Guard.name]: the request keeps the user and the token of each guard
  /// under that name, so the active guard, the user cache and the token
  /// slot always agree.
  ///
  /// Throws [ConfigException] for a guard whose [Guard.name] is not [name],
  /// and for a guard named like another registered guard, which would share
  /// its user and its token on every request. Registering the same guard
  /// object again changes nothing.
  void register(String name, Guard<Authenticatable> guard) {
    if (guard.name != name) {
      throw ConfigException(
        'Auth guard [${guard.name}] (a ${guard.runtimeType}) cannot be '
        'registered as [$name]: a guard is registered under its own name. '
        "Create it with name: '$name', or register it as "
        '[${guard.name}].',
      );
    }
    final existing = _guards[name];
    if (existing != null && !identical(existing, guard)) {
      throw ConfigException(
        'Auth guard [$name] (a ${guard.runtimeType}) cannot be registered: '
        'the guard [$name] (a ${existing.runtimeType}) is registered '
        'already, and two guards of one name would share the user and the '
        'token of every request. Give one of them another name.',
      );
    }
    _guards[name] = guard;
  }

  /// Registers a Sanctum-style [TokenGuard]; [keyType] is the tokens
  /// table's key ([TokenGuard.keyType]: `KeyType.uuid` or `KeyType.ulid`
  /// for a `PersonalAccessToken` model with `HasUuids` or `HasUlids`).
  TokenGuard<T> token<T extends Authenticatable>(
    String name,
    UserProvider<T> provider, {
    Duration? expiration,
    String? table,
    KeyType keyType = KeyType.autoInt,
  }) {
    final guard = TokenGuard<T>(
      name: name,
      provider: provider,
      table: table ?? config.tokenTable,
      expiration: expiration ?? config.tokenExpiration,
      tokenPrefix: config.tokenPrefix,
      keyType: keyType,
    );
    register(name, guard);
    return guard;
  }

  /// Registers a [JwtGuard]; the codec defaults to the `JWT_*` settings
  /// (HS256 with `JWT_SECRET` or `APP_KEY`, EdDSA with `JWT_PUBLIC_KEY`, or
  /// ES256 with `JWT_PUBLIC_KEY` and `JWT_PRIVATE_KEY` in PEM).
  JwtGuard<T> jwt<T extends Authenticatable>(
    String name,
    UserProvider<T> provider, {
    JwtCodec? codec,
    Duration? ttl,
    JwtDenylist? denylist,
  }) {
    final guard = JwtGuard<T>(
      name: name,
      provider: provider,
      codec: codec ?? defaultJwtCodec(),
      ttl: ttl ?? config.jwtTtl,
      denylist: denylist ?? jwtDenylist,
      subjectClass: config.jwtSubjectClass,
      issuerClaim: config.jwtIssuerClaim,
    );
    register(name, guard);
    return guard;
  }

  /// Registers a closure guard (`Auth::viaRequest`).
  ClosureGuard<T> viaRequest<T extends Authenticatable>(
    String name,
    FutureOr<T?> Function(Request request) resolver, {
    UserProvider<T>? provider,
  }) {
    final guard = ClosureGuard<T>(
      name: name,
      resolver: resolver,
      provider: provider,
    );
    register(name, guard);
    return guard;
  }

  /// The ES256 key of `JWT_PUBLIC_KEY` and `JWT_PRIVATE_KEY`, PEM or
  /// `file://` paths as tymon/jwt-auth takes them.
  Es256JwtKey _es256Key() {
    String? read(String variable, String? value) {
      if (value == null || value.trim().isEmpty) {
        return null;
      }
      if (!value.startsWith('file://')) {
        return value;
      }
      final path = value.substring('file://'.length);
      try {
        return File(path).readAsStringSync();
      } on FileSystemException catch (error) {
        throw ConfigException(
          '$variable: "$path" cannot be read: '
          '${error.osError?.message ?? error.message}.',
        );
      }
    }

    final public = read('JWT_PUBLIC_KEY', config.jwtPublicKey);
    final private = read('JWT_PRIVATE_KEY', config.jwtPrivateKey);
    if (public == null && private == null) {
      throw const ConfigException(
        'JWT_ALGO=ES256 requires JWT_PUBLIC_KEY to verify and '
        'JWT_PRIVATE_KEY to sign: PEM, or file:// and a path, as '
        'tymon/jwt-auth reads them. Generate a key with `openssl ecparam '
        '-name prime256v1 -genkey -noout -out jwt-private.pem`.',
      );
    }
    try {
      return Es256JwtKey.fromPem(
        privateKey: private,
        publicKey: public,
        kid: config.jwtKid,
      );
    } on FormatException catch (error) {
      throw ConfigException(
        'JWT_ALGO=ES256: JWT_PUBLIC_KEY / JWT_PRIVATE_KEY is not a P-256 '
        'key: ${error.message}',
      );
    }
  }

  /// Builds the codec described by [config].
  JwtCodec defaultJwtCodec() {
    final keys = <JwtKey>[];
    final publicKey = config.jwtPublicKey;
    if (config.jwtAlgorithm == .rs256) {
      // Without this, a config made in code would fall through to the HMAC
      // branch below.
      throw AuthConfig._rs256Guard;
    }
    if (config.jwtAlgorithm == .es256) {
      keys.add(_es256Key());
    } else if (config.jwtAlgorithm == .eddsa) {
      if (publicKey == null || publicKey.isEmpty) {
        throw const ConfigException(
          'JWT_ALGO=EdDSA requires JWT_PUBLIC_KEY (and JWT_PRIVATE_KEY to '
          'sign): the base64 of `publicKey` and `seed` of '
          '`Ed25519JwtKey.generate()`.',
        );
      }
      final seed = config.jwtPrivateKey;
      // A fresh error naming the variable: base64.decode's quotes its
      // input, which for JWT_PRIVATE_KEY is the private seed.
      List<int> decode(String name, String value) {
        try {
          return base64.decode(value);
        } on FormatException {
          throw ConfigException(
            'JWT_ALGO=EdDSA: $name is not base64. JWT_PUBLIC_KEY and '
            'JWT_PRIVATE_KEY are the base64 of `publicKey` and `seed` of '
            '`Ed25519JwtKey.generate()`.',
          );
        }
      }

      keys.add(
        Ed25519JwtKey(
          publicKey: decode('JWT_PUBLIC_KEY', publicKey),
          seed: seed == null || seed.isEmpty
              ? null
              : decode('JWT_PRIVATE_KEY', seed),
          kid: config.jwtKid,
        ),
      );
    } else {
      final secret = config.jwtSecret ?? _appKey;
      if (secret == null || secret.isEmpty) {
        throw const ConfigException(
          'JWT guards need JWT_SECRET (or APP_KEY) to sign HS256 tokens.',
        );
      }
      final bytes = _hmacSecretBytes(secret);
      if (bytes.length < 32) {
        throw ConfigException(
          'JWT_SECRET must be at least 32 bytes (256 bits) for HS256; '
          'got ${bytes.length}. Generate one with `dartisan key:generate`.',
        );
      }
      final effective = hmacEffectiveLength(bytes);
      if (effective < minHmacEffectiveLength) {
        final variable = config.jwtSecret == null ? 'APP_KEY' : 'JWT_SECRET';
        throw ConfigException(
          '$variable must keep at least $minHmacEffectiveLength bytes once '
          'its trailing zero bytes are removed to sign HS256 tokens; got '
          '$effective. HMAC pads a key with zero bytes, so this one is the '
          'empty key or close to it, and anybody could sign a token the JWT '
          'guard accepts. Generate one with `dartisan key:generate`.',
        );
      }
      keys.add(HmacJwtKey(bytes, kid: config.jwtKid));
    }
    return JwtCodec(
      keys: keys,
      previousKeys: config.jwtAlgorithm == .hs256
          ? _previousHmacKeys ??= _readPreviousHmacKeys()
          : const <JwtKey>[],
      leeway: config.jwtLeeway,
      issuer: config.jwtIssuer,
      audience: config.jwtAudience,
      requiredClaims: config.jwtRequiredClaims,
    );
  }

  /// The bytes HS256 keys with: those of a `base64:` secret, the UTF-8 of
  /// any other, as 1.28 and earlier read `JWT_SECRET` and `APP_KEY`.
  static List<int> _hmacSecretBytes(String secret) =>
      secret.startsWith('base64:')
      ? Encrypter.parseKey(secret)
      : utf8.encode(secret);

  /// The keys of `JWT_PREVIOUS_SECRETS`, whether the guard signs with
  /// `JWT_SECRET` or with `APP_KEY`, read as that secret is. An entry
  /// counts when it would do as the secret in use: at least 32 bytes, at
  /// least [minHmacEffectiveLength] of them left once the trailing zero
  /// bytes are removed, valid base64 after `base64:`. Any other non-blank
  /// entry is skipped with a warning naming its position; blank ones
  /// silently. The keys have no `kid`, so they verify whatever `kid` a
  /// token holds.
  List<JwtKey> _readPreviousHmacKeys() {
    final previous = <JwtKey>[];
    var position = 0;
    for (final value in config.jwtPreviousSecrets) {
      position++;
      if (value.trim().isEmpty) {
        continue;
      }
      List<int>? bytes;
      try {
        bytes = _hmacSecretBytes(value);
      } on EncryptException {
        bytes = null;
      }
      if (bytes == null ||
          bytes.length < 32 ||
          hmacEffectiveLength(bytes) < minHmacEffectiveLength) {
        // The position, never the value: the log must not hold a key.
        _onConfigWarning?.call(
          'JWT_PREVIOUS_SECRETS: secret $position is not a secret JWT guards '
          'accept (at least 32 bytes, at least $minHmacEffectiveLength of '
          'them left once trailing zero bytes are removed, valid base64 '
          'after "base64:"), so the tokens it signed are refused. Remove '
          'it, or correct it.',
        );
        continue;
      }
      previous.add(HmacJwtKey(bytes));
    }
    return List<JwtKey>.unmodifiable(previous);
  }

  /// The guard called [name], or the request-active/default guard.
  Guard<Authenticatable> guard([String? name]) {
    final resolved = name ?? _activeGuard() ?? defaultGuard;
    final guard = _guards[resolved];
    if (guard == null) {
      throw StateError(
        'Auth guard [$resolved] is not defined. Register it with '
        "withAuth((auth) => auth.token('$resolved', provider)).",
      );
    }
    return guard;
  }

  /// Changes the process-wide default guard (boot time).
  void shouldUse(String name) => _defaultOverride = name;

  /// Makes [name] the default guard for the current request/scope only.
  void useForRequest(String name) => AuthScope.state().activeGuard = name;

  /// The authenticated user of the guard, or null.
  Future<T?> user<T extends Authenticatable>({String? guard}) async {
    final asked = this.guard(guard);
    if (asked is RequestGuard<Authenticatable> && _keepsUser(asked)) {
      final state = AuthScope.state();
      if (state.resolved.contains(asked.name)) {
        return asked.heldIn(state) as T?;
      }
    }
    return await asked.user() as T?;
  }

  /// Whether [guard] is one of the framework's that have [RequestGuard.user]
  /// as it is: the user it found is the one that the request holds under its
  /// name. A guard of an application may answer in a way of its own.
  static bool _keepsUser(Guard<Authenticatable> guard) =>
      guard is TokenGuard<Authenticatable> ||
      guard is JwtGuard<Authenticatable>;

  /// The authenticated user, for code that also runs where there is nobody
  /// to ask (a log, a feature flag, a policy): null for a guest, and also
  /// without a guard of that name and outside a request (a job, a command),
  /// where [user] may throw a [StateError].
  ///
  /// Nothing else is taken for a guest: when the guard cannot read the user
  /// (its store is down), its error goes on to the caller. Code that caught
  /// it and went on would do for every guest what one user asked for.
  Future<Authenticatable?> optionalUser({String? guard}) async {
    // Not with an error to catch: a missing default guard, which the boot
    // warned of, would throw one for every throttled request.
    final asked = _guards[guard ?? _activeGuard() ?? defaultGuard];
    if (asked == null) {
      return null;
    }
    try {
      return await asked.user();
    } on StateError {
      if (AuthScope.request() == null) {
        return null;
      }
      rethrow;
    }
  }

  /// The authenticated user's id, or null.
  Future<Object?> id({String? guard}) => this.guard(guard).id();

  /// Whether a user is authenticated.
  Future<bool> check({String? guard}) => this.guard(guard).check();

  /// Whether the request is a guest's.
  Future<bool> guest({String? guard}) => this.guard(guard).guest();

  /// Authenticates [user] for the rest of the request.
  void setUser(Authenticatable user, {String? guard}) =>
      this.guard(guard).setUser(user);

  /// Forgets the authenticated user for the rest of the request.
  void forgetUser({String? guard}) => this.guard(guard).forgetUser();

  /// Validates credentials without authenticating the request.
  Future<bool> validate(Map<String, Object?> credentials, {String? guard}) =>
      this.guard(guard).validate(credentials);

  /// Looks up and validates credentials; returns the user when they match.
  Future<T?> retrieveByCredentials<T extends Authenticatable>(
    Map<String, Object?> credentials, {
    String? guard,
  }) async {
    final provider = this.guard(guard).provider;
    if (provider == null) {
      throw StateError(
        'Guard [${guard ?? defaultGuard}] has no user provider.',
      );
    }
    final user = await provider.retrieveByCredentials(credentials);
    if (user == null) {
      await equalizeLoginTiming(credentials, provider: provider);
      return null;
    }
    if (!await provider.validateCredentials(user, credentials)) {
      return null;
    }
    await provider.rehashPasswordIfRequired(user, credentials);
    return user as T?;
  }

  /// Authenticates the current request only (no token/session).
  Future<bool> once(Map<String, Object?> credentials, {String? guard}) async {
    // The request may have another active guard once the user is found.
    final asked = this.guard(guard);
    final user = await retrieveByCredentials<Authenticatable>(
      credentials,
      guard: asked.name,
    );
    if (user == null) {
      return false;
    }
    asked.setUser(user);
    return true;
  }

  /// Authenticates the current request as the user with [id].
  Future<T?> onceUsingId<T extends Authenticatable>(
    Object id, {
    String? guard,
  }) async {
    final asked = this.guard(guard);
    final user = await asked.provider?.retrieveById(id);
    if (user != null) {
      asked.setUser(user);
    }
    return user as T?;
  }

  /// The token guard named [name], or the first registered one.
  TokenGuard<Authenticatable> tokenGuard([String? name]) =>
      _guardOfType<TokenGuard<Authenticatable>>(name, 'TokenGuard');

  /// The JWT guard named [name], or the first registered one.
  JwtGuard<Authenticatable> jwtGuard([String? name]) =>
      _guardOfType<JwtGuard<Authenticatable>>(name, 'JwtGuard');

  /// Issues a personal access token (`$user->createToken()`).
  Future<NewAccessToken> issueToken(
    Authenticatable user,
    String name, {
    List<String> abilities = const <String>['*'],
    DateTime? expiresAt,
    String? guard,
  }) =>
      tokenGuard(guard)
          .issue(user, name, abilities: abilities, expiresAt: expiresAt);

  /// Issues a JWT for [user].
  Future<String> issueJwt(
    Authenticatable user, {
    Duration? ttl,
    Map<String, Object?> claims = const <String, Object?>{},
    String? guard,
  }) => jwtGuard(guard).issue(user, ttl: ttl, claims: claims);

  G _guardOfType<G extends Guard<Authenticatable>>(String? name, String label) {
    if (name != null) {
      final guard = this.guard(name);
      if (guard is G) {
        return guard;
      }
      throw StateError('Auth guard [$name] is not a $label.');
    }
    final active = _activeGuard() ?? defaultGuard;
    final preferred = _guards[active];
    if (preferred is G) {
      return preferred;
    }
    for (final guard in _guards.values) {
      if (guard is G) {
        return guard;
      }
    }
    throw StateError('No $label is registered. Add one in withAuth().');
  }

  String? _activeGuard() {
    try {
      return AuthScope.state().activeGuard;
    } on StateError {
      return null;
    }
  }
}

/// `auth` / `auth:token,jwt` — tries each guard in order and activates the
/// first that authenticates; otherwise 401 `{"message":"Unauthenticated."}`,
/// or a redirect to the login page for a browser ([guestRedirectFor]).
final class AuthenticateMiddleware
    implements PrioritizedMiddleware, MiddlewareStep {
  @override
  MiddlewarePriority get priority => MiddlewarePriority.authenticate;

  /// The `auth` middleware: 401 unless one of [guards] (the default one
  /// when empty) authenticates the request.
  const AuthenticateMiddleware([this.guards = const <String>[]]);

  /// The guards tried, in order.
  final List<String> guards;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @internal
  @override
  Response after(Request request, Response response) => response;

  @internal
  @override
  Future<Response?> before(Request request) async {
    final auth = Container.current.make<AuthManager>();
    final names = guards.isEmpty ? <String>[auth.defaultGuard] : guards;
    for (final name in names) {
      final guard = auth.guard(name);
      if (AuthManager._keepsUser(guard)
          ? await guard.user() != null
          : await guard.check()) {
        auth.useForRequest(name);
        return null;
      }
    }
    throw AuthenticationException(
      guards: names,
      redirectTo: guestRedirectFor(request),
    );
  }
}

/// Auth helpers on the request (`$request->user()`, `bearerToken()`).
extension RequestAuth on Request {
  /// The `Authorization: Bearer` value, if any.
  String? bearerToken() => bearerTokenOf(this);

  /// The auth manager of the current container.
  AuthManager get auth => Container.current.make<AuthManager>();

  /// The gate of the current container.
  AuthorizationGate get gate => Container.current.make<AuthorizationGate>();

  /// The authenticated user (via [guard] or the active/default guard).
  Future<T?> user<T extends Authenticatable>({String? guard}) =>
      auth.user<T>(guard: guard);

  /// Throws 403 unless the current user may perform [ability].
  Future<AuthResponse> authorize(
    String ability, [
    List<Object?> args = const <Object?>[],
  ]) => gate.authorize(ability, args);

  /// Whether the request's user may do [ability] with [args].
  Future<bool> can(String ability, [List<Object?> args = const <Object?>[]]) =>
      gate.allows(ability, args);

  /// Whether the request's user may not do [ability].
  Future<bool> cannot(
    String ability, [
    List<Object?> args = const <Object?>[],
  ]) => gate.denies(ability, args);
}
