import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'crypto.dart';
import 'middleware.dart';
import 'nonces.dart';
import 'profiles.dart';
import 'route_patterns.dart';
import 'sessions.dart';
import 'zstd_compressor.dart';
import 'zstd_encoder.dart';

/// teobiefy's settings, under the names the Laravel application reads (`config/app.php`), so one `.env` serves both:
/// `LIBSODIUM_SESSION_TTL` (seconds, 1800), `LIBSODIUM_PAYLOAD_V2_ENABLED`
/// (false), `LIBSODIUM_LEGACY_KEY_ENABLED` (false) and
/// `LIBSODIUM_LEGACY_KEY`.
final class TeobiefyConfig implements ConfigSection {
  /// Teobiefy settings; usually from `.env` (`TEOBIEFY_*`).
  const TeobiefyConfig({
    this.sessionTtl = const Duration(seconds: 1800),
    this.payloadV2 = false,
    this.legacyKeyEnabled = false,
    this.legacyKey = '',
    this.strictPayload = false,
    this.zstdStored = false,
  });

  /// The settings in `TEOBIEFY_*`.
  factory TeobiefyConfig.fromEnv(Env env) => TeobiefyConfig(
    sessionTtl: Duration(seconds: env.integer('LIBSODIUM_SESSION_TTL', 1800)),
    payloadV2: env.boolean('LIBSODIUM_PAYLOAD_V2_ENABLED', false),
    legacyKeyEnabled: env.boolean('LIBSODIUM_LEGACY_KEY_ENABLED', false),
    legacyKey: env.string('LIBSODIUM_LEGACY_KEY', ''),
    strictPayload: env.boolean('LIBSODIUM_STRICT_PAYLOAD', false),
    zstdStored: zstdStoredSetting(env.maybeString('TEOBIEFY_ZSTD')) ?? false,
  );

  /// How long a client session lasts.
  final Duration sessionTtl;

  /// Only the decrypted payload reaches the handler: clear keys sent beside
  /// `data_enc` are dropped, and a clear body from a client that holds a
  /// session is `406`. Off by default, as the Laravel application merges
  /// clear keys and accepts clear bodies; turn it on once every client
  /// encrypts everything (`LIBSODIUM_STRICT_PAYLOAD`).
  final bool strictPayload;

  /// Responses seal the zstd bytes directly (`enc_v: 2`) instead of their
  /// base64; only for clients that recognise it.
  final bool payloadV2;

  /// Accept the old static key for clients without a session. That key was
  /// shipped to browsers and must be treated as public: a bridge during a
  /// rollout, never a protection.
  final bool legacyKeyEnabled;

  /// The key of the legacy format.
  final String legacyKey;

  /// Responses are Zstandard frames of stored blocks
  /// ([TeobiefyCrypto.zstdStoredFrame]), as before 1.29, instead of
  /// compressed ones ([TeobiefyCrypto.zstdFrame]): `TEOBIEFY_ZSTD=stored`.
  /// Off by default (`compressed`). Both are frames every zstd decoder
  /// reads; this is a way back should a client mishandle compressed ones.
  /// An encoder given to `withTeobiefy(zstdEncoder:)` is used whatever
  /// this says; this then chooses only its fallback.
  /// [TeobiefyProfilesConfig.zstdStored] reads the same variable.
  final bool zstdStored;

  /// Warns while the legacy key is accepted, and for a `TEOBIEFY_ZSTD`
  /// that is neither `compressed` nor `stored`; fails when the legacy key
  /// is not a key.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final teobiefy = config.section<TeobiefyConfig>();
    final zstd = switch (zstdSettingWarning(env.maybeString('TEOBIEFY_ZSTD'))) {
      final String warning => ConfigIssue(ConfigIssueLevel.warning, warning),
      null => null,
    };
    if (!teobiefy.legacyKeyEnabled) {
      return [?zstd];
    }
    final key = TeobiefyCrypto.strictBase64(teobiefy.legacyKey);
    return [
      ?zstd,
      if (key == null || key.length != 32)
        const ConfigIssue(
          ConfigIssueLevel.error,
          'Teobiefy: LIBSODIUM_LEGACY_KEY_ENABLED is true but '
          'LIBSODIUM_LEGACY_KEY is not a base64 32-byte key.',
        )
      else
        const ConfigIssue(
          ConfigIssueLevel.warning,
          'Teobiefy: LIBSODIUM_LEGACY_KEY_ENABLED accepts the static key, '
          'which clients have seen; disable it once every client handshakes.',
        ),
    ];
  }

  @override
  String get key => 'teobiefy';

  @override
  Map<String, Object?> toMap() => {
    'session_ttl': sessionTtl.inSeconds,
    'payload_v2': payloadV2,
    'legacy_key_enabled': legacyKeyEnabled,
    'legacy_key': legacyKey.isEmpty ? '' : '********',
    'strict_payload': strictPayload,
    'zstd': zstdStored ? 'stored' : 'compressed',
  };
}

/// The sessions and settings the middleware and the handshake share.
final class TeobiefyService {
  /// The service holding [sessions] with [config]; [zstdEncoder] frames
  /// the responses the `teobiefy` middleware seals, and without it the
  /// writer [config] chooses ([TeobiefyConfig.zstdStored]).
  TeobiefyService(
    this.sessions,
    this.config, {
    TeobiefyZstdEncoder? zstdEncoder,
  }) : zstdEncoder =
           zstdEncoder ?? teobiefyBuiltInFrame(stored: config.zstdStored),
       legacyKey = config.legacyKeyEnabled
           ? switch (TeobiefyCrypto.strictBase64(config.legacyKey)) {
               final Uint8List key when key.length == 32 => key,
               _ => null,
             }
           : null;

  /// The client sessions.
  final TeobiefySessions sessions;

  /// The settings.
  final TeobiefyConfig config;

  /// The static key when it is accepted, else null.
  final Uint8List? legacyKey;

  /// Frames the JSON of each response's `data` before it is sealed: the
  /// encoder `withTeobiefy(zstdEncoder:)` gave, whatever `TEOBIEFY_ZSTD`
  /// says; else [TeobiefyCrypto.zstdFrame], or
  /// [TeobiefyCrypto.zstdStoredFrame] with `TEOBIEFY_ZSTD=stored`. See
  /// [TeobiefyZstdEncoder] for the contract and for what happens when it
  /// fails: the fallback is the writer `TEOBIEFY_ZSTD` chooses.
  final TeobiefyZstdEncoder zstdEncoder;
}

/// `withTeobiefy()` on the application builder.
extension TeobiefyApplicationBuilder on ApplicationBuilder {
  /// Adds teobiefy's v1 protocol: [TeobiefyConfig] from `.env`, the
  /// `teobiefy` middleware and [Teobiefy.handshake]. Sessions are kept in
  /// the default cache store, or in the `process` store when the default
  /// keeps a copy per isolate (a handshake on one worker must hold on the
  /// others).
  ///
  /// [encryptResponse] is the `teobiefy` middleware's
  /// [TeobiefyMiddleware.encryptResponse]: which answers are encrypted.
  /// Without it every JSON answer with `data` is, as before.
  ///
  /// ```dart
  /// .withTeobiefy(
  ///   encryptResponse: (request) =>
  ///       Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
  /// )
  /// ```
  ///
  /// [zstdEncoder] frames the JSON of every response the middleware seals,
  /// in place of the built-in writer: [TeobiefyCrypto.zstdFrame], which
  /// compresses in pure Dart, or with `TEOBIEFY_ZSTD=stored`
  /// [TeobiefyCrypto.zstdStoredFrame]'s stored blocks. An encoder given
  /// here is used whatever `TEOBIEFY_ZSTD` says (libzstd through FFI, say,
  /// for other levels or speed). It must return a complete Zstandard
  /// frame, and one that fails falls back to the built-in writer that
  /// `TEOBIEFY_ZSTD` chooses ([TeobiefyZstdEncoder]). It belongs to this
  /// application: another application, a test's included, keeps its own.
  ApplicationBuilder withTeobiefy({
    bool Function(Request request)? encryptResponse,
    TeobiefyZstdEncoder? zstdEncoder,
  }) => withConfig<TeobiefyConfig>(TeobiefyConfig.fromEnv)
      .withConfigCheck(TeobiefyConfig.check)
      .withBindings(
        (container) => container.singleton<TeobiefyService>((c) {
          final config = c.make<ConfigRepository>().section<TeobiefyConfig>();
          final cache = c.make<CacheManager>();
          final store = cache.store();
          return TeobiefyService(
            TeobiefySessions(
              store.store.scope == StateScope.isolate
                  ? cache.store('process')
                  : store,
              ttl: config.sessionTtl,
              nonces: teobiefyNonces(c),
            ),
            config,
            zstdEncoder: zstdEncoder,
          );
        }),
      )
      .withTeobiefyNonces()
      .withMiddleware(
        (middleware) => middleware.alias(
          'teobiefy',
          // Without a function, the instance of 1.28 and earlier:
          // `const TeobiefyMiddleware()` itself.
          encryptResponse == null
              ? const TeobiefyMiddleware()
              : TeobiefyMiddleware(encryptResponse: encryptResponse),
        ),
      );
}

/// `withTeobiefyProfiles()` on the application builder.
extension TeobiefyProfilesApplicationBuilder on ApplicationBuilder {
  /// Adds the payload profiles of teobiefy-laravel-api-response 0.3 and
  /// the `teobiefy.profile` middleware: [TeobiefyProfilesConfig] from
  /// `.env`, plus what `config/teobiefy.php` keeps in arrays: [keys] and
  /// [signingKeys] by id, and the `route_profiles` patterns (`api/v1/*`,
  /// a route name) of each direction.
  ///
  /// This runs before `.env` is read. [keysFromEnv] and [signingKeysFromEnv]
  /// are called once it is, and what they give is added to [keys] and
  /// [signingKeys]: `(env) => {'v1': env.string('TEOBIEFY_KEY_V1')}`, where a
  /// variable that is not set stops the boot.
  ///
  /// [zstdEncoder] frames the `compressed` profiles' payloads, as in
  /// `withTeobiefy`, whatever `TEOBIEFY_ZSTD` says
  /// ([TeobiefyProfiles.zstdEncoder]).
  ApplicationBuilder withTeobiefyProfiles({
    Map<String, String> keys = const {},
    Map<String, String> signingKeys = const {},
    Map<String, String> Function(Env env)? keysFromEnv,
    Map<String, String> Function(Env env)? signingKeysFromEnv,
    Map<String, String> responseProfiles = const {},
    Map<String, String> requestProfiles = const {},
    TeobiefyProfile defaultResponse = TeobiefyProfile.plain,
    TeobiefyProfile defaultRequest = TeobiefyProfile.plain,
    TeobiefyZstdEncoder? zstdEncoder,
  }) {
    final keysOf = _oncePerEnv(keys, keysFromEnv);
    final signingKeysOf = _oncePerEnv(signingKeys, signingKeysFromEnv);
    return withConfig<TeobiefyProfilesConfig>(TeobiefyProfilesConfig.fromEnv)
        .withConfigCheck(TeobiefyProfilesConfig.check)
        .withConfigCheck((env, config) {
          final profiles = config.section<TeobiefyProfilesConfig>();
          final allKeys = keysOf(env);
          final allSigningKeys = signingKeysOf(env);
          return [
            ?_activeKeyIssue(
              'keys',
              allKeys,
              'TEOBIEFY_ENCRYPTION',
              activeKid: profiles.encryptionKid,
              singleKey: profiles.encryptionKey,
            ),
            ?_activeKeyIssue(
              'signingKeys',
              allSigningKeys,
              'TEOBIEFY_SIGNING',
              activeKid: profiles.signingKid,
              singleKey: profiles.signingKey,
            ),
            ?_keyLengthIssue(
              'keys',
              allKeys,
              'TEOBIEFY_ENCRYPTION_KEY',
              singleKey: profiles.encryptionKey,
              fits: (length) => length == 32,
              needed: '32 bytes',
            ),
            ?_keyLengthIssue(
              'signingKeys',
              allSigningKeys,
              'TEOBIEFY_SIGNING_KEY',
              singleKey: profiles.signingKey,
              fits: (length) => length >= 32,
              needed: 'at least 32 bytes',
            ),
          ];
        })
        .withBindings(
          (container) => container.singleton<TeobiefyProfiles>((c) {
            final config = c
                .make<ConfigRepository>()
                .section<TeobiefyProfilesConfig>();
            final env = c.make<Env>();
            return TeobiefyProfiles(
              config,
              encryption: TeobiefyKeyRing(
                keys: keysOf(env),
                activeKid: config.encryptionKid,
                legacyKey: config.encryptionKey,
              ),
              signing: TeobiefyKeyRing(
                keys: signingKeysOf(env),
                activeKid: config.signingKid,
                legacyKey: config.signingKey,
              ),
              // A nonce must be seen by every worker.
              replayStore: teobiefyNonces(c),
              zstdEncoder: zstdEncoder,
            );
          }),
        )
        .withTeobiefyNonces()
        .withMiddleware(
          (middleware) => middleware.aliasFactory('teobiefy.profile', (params) {
            final response = params.isEmpty
                ? null
                : TeobiefyProfile.from(params.first);
            return TeobiefyProfileMiddleware(
              routeResponses: responseProfiles,
              routeRequests: requestProfiles,
              defaultResponse: defaultResponse,
              defaultRequest: defaultRequest,
              response: response,
              request: params.length > 1
                  ? TeobiefyProfile.from(params[1])
                  : response,
            );
          }),
        );
  }
}

/// [keys], as they are by then, with what [fromEnv] gave when it was asked,
/// once for each application: those that the config check has seen are in use.
Map<String, String> Function(Env env) _oncePerEnv(
  Map<String, String> keys,
  Map<String, String> Function(Env env)? fromEnv,
) {
  final made = Expando<Map<String, String>>();
  return (env) => fromEnv == null
      ? keys
      : {
          ...keys,
          ...made[env] ??= {...fromEnv(env)},
        };
}

/// What keeps [keys], given to `withTeobiefyProfiles` as [argument], from
/// writing a body ([TeobiefyKeyRing.active] throws then); null when nothing
/// does. A warning: an application that only reads bodies works without.
ConfigIssue? _activeKeyIssue(
  String argument,
  Map<String, String> keys,
  String variable, {
  required String? activeKid,
  required String? singleKey,
}) {
  final ids = [
    for (final MapEntry(:key, :value) in keys.entries)
      if (value.isNotEmpty) key,
  ];
  final hasSingle = singleKey != null && singleKey.isNotEmpty;
  if (ids.isEmpty ||
      (activeKid == null ? hasSingle : ids.contains(activeKid))) {
    return null;
  }
  return ConfigIssue(
    ConfigIssueLevel.warning,
    '${activeKid == null ? '${variable}_ACTIVE_KID is not set' : '${variable}_ACTIVE_KID=$activeKid is not one of the $argument'}'
    ': a response of such a profile is a 500. Set it to the id of the key '
    'new ones are written with (withTeobiefyProfiles($argument:) has '
    '${ids.join(', ')}).',
  );
}

/// Which of [keys] and [singleKey] are not of a length that [fits]: a body
/// written or read with one is a 500. Named by their ids; a warning, as
/// [_activeKeyIssue]'s: it may be a key that nothing uses any more.
ConfigIssue? _keyLengthIssue(
  String argument,
  Map<String, String> keys,
  String variable, {
  required String? singleKey,
  required bool Function(int length) fits,
  required String needed,
}) {
  bool wrong(String? material) =>
      material != null &&
      material.isNotEmpty &&
      !fits(TeobiefyKeyRing.decodeMaterial(material).length);
  final ids = [
    for (final MapEntry(:key, :value) in keys.entries)
      if (wrong(value)) key,
  ];
  final named = [
    if (wrong(singleKey)) variable,
    if (ids.isNotEmpty) '$argument ${ids.join(', ')}',
  ];
  return named.isEmpty
      ? null
      : ConfigIssue(
          ConfigIssueLevel.warning,
          '${named.join(', ')} ($variable): not $needed, so every '
          'body written or read with it is a 500. Give base64 of the bytes, '
          'or the text itself; hex is not decoded.',
        );
}

/// teobiefy from anywhere in a request.
abstract final class Teobiefy {
  /// The Teobiefy service of the current container.
  static TeobiefyService get service =>
      Container.current.make<TeobiefyService>();

  /// Set on the request by [handshake], so the middleware leaves its
  /// answer in clear: the client has no key yet. To leave the answers of
  /// other routes in clear, use [TeobiefyMiddleware.encryptResponse].
  static const String handshakeAttribute = 'teobiefy.handshake';

  /// Laravel's `$request->routeIs(...$patterns)`: whether the name of the
  /// request's route matches one of [patterns], as `Str::is` matches (`*`
  /// stands for any text, dots included; the rest, case included, for
  /// itself; anchored at both ends, so `comments.*` takes `comments.index`
  /// and not `admin.comments.index`). False for a request without a route
  /// or whose route has no name. For [TeobiefyMiddleware.encryptResponse].
  static bool routeIs(Request request, Iterable<String> patterns) {
    final name = request.route?.routeName;
    return name != null &&
        patterns.any((pattern) => teobiefyPatternMatches(pattern, name));
  }

  /// `POST /api/v1/session-key` (`SessionKeyController@store`): the
  /// client's X25519 public key in, the server's and a session id out.
  /// Unauthenticated by design (public endpoints encrypt too); limit it as
  /// the Laravel route does:
  ///
  /// ```dart
  /// router.post('/api/v1/session-key', Teobiefy.handshake)
  ///     .middleware(const ['throttle:30,1'])
  ///     .name('session-key.store');
  /// ```
  static Future<Response> handshake(Request request) async {
    request.attributes[handshakeAttribute] = true;
    final data = await request.validate({
      'client_public_key': 'required|string|max:64',
    });
    final TeobiefyHandshake session;
    try {
      session = await service.sessions.establish(
        data.string('client_public_key'),
      );
    } on ArgumentError catch (error) {
      return api(422, '${error.message}', null);
    }
    return api(200, 'Sesi enkripsi berhasil dibuat.', {
      'session_id': session.sessionId,
      'server_public_key': session.serverPublicKey,
      'expires_in': session.expiresIn,
    });
  }

  /// `409` asking the client to handshake again, as `SessionKeyService::
  /// requiredResponse()`.
  static Response sessionKeyRequired() => Response.json({
    'status': 409,
    'message': 'Sesi enkripsi tidak tersedia atau telah kedaluwarsa.',
    'data': null,
    'type': 'SESSION_KEY_REQUIRED',
  }, status: 409);

  /// `406` for a body that does not decrypt. (The Laravel middleware
  /// calls `api()->error(406, ...)`, whose arguments are
  /// message and data, and so answers 500; this is the 406 it means.)
  static Response invalidPayload() => api(406, 'Invalid payload', null);

  /// obiefy/api-response's `api($status, $message, $data)` with the
  /// Laravel application's settings: `status`, `message`, `data`, and
  /// `data_count` for non-empty arrays and objects; the HTTP status
  /// matches. [includeDataCount] false is `include_data_count => false`
  /// in `config/teobiefy.php`.
  static Response api(
    int status,
    String message,
    Object? data, {
    bool includeDataCount = true,
  }) => Response.json({
    'status': status,
    'message': message,
    'data': data,
    if (includeDataCount)
      if (data case Map<Object?, Object?>(isNotEmpty: true))
        'data_count': data.length
      else if (data case List<Object?>(isNotEmpty: true))
        'data_count': data.length,
  }, status: status);
}
