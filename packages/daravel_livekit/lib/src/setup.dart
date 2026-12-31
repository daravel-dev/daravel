import 'package:daravel/daravel.dart';

import 'grants.dart';
import 'room_service.dart';
import 'token.dart';
import 'webhook.dart';

/// The LiveKit server (`LIVEKIT_URL`, or `LIVEKIT_HOST` as older apps name
/// it) and its API key and secret (`LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`
/// or `LIVEKIT_SECRET_KEY`).
final class LivekitConfig implements ConfigSection {
  /// LiveKit settings; usually from `.env` (`LIVEKIT_*`).
  const LivekitConfig({
    this.url = 'http://127.0.0.1:7880',
    this.apiKey = '',
    this.apiSecret = '',
  });

  /// The settings in `LIVEKIT_URL`, `LIVEKIT_API_KEY` and
  /// `LIVEKIT_API_SECRET`.
  factory LivekitConfig.fromEnv(Env env) {
    // An empty one leaves its other name; whitespace is for [check] to refuse.
    String? read(String key) {
      final value = env.maybeString(key);
      return value == null || value.isEmpty ? null : value;
    }

    return LivekitConfig(
      url:
          read('LIVEKIT_URL') ??
          read('LIVEKIT_HOST') ??
          'http://127.0.0.1:7880',
      apiKey: env.string('LIVEKIT_API_KEY', ''),
      apiSecret: read('LIVEKIT_API_SECRET') ?? read('LIVEKIT_SECRET_KEY') ?? '',
    );
  }

  /// The server URL clients connect to.
  final String url;

  /// The API key.
  final String apiKey;

  /// The API secret.
  final String apiSecret;

  /// Warns when the key and the secret are missing (LiveKit is not in use
  /// yet); fails the boot when the key is set but the secret is not, since
  /// an empty secret would sign tokens LiveKit refuses and verify webhooks
  /// anyone could forge.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final livekit = config.section<LivekitConfig>();
    bool blank(String value) => value.isNotEmpty && value.trim().isEmpty;
    return [
      // Set, but only whitespace: a mistake, not LiveKit left unused.
      if (blank(livekit.apiKey) || blank(livekit.apiSecret))
        const ConfigIssue(
          ConfigIssueLevel.error,
          'LiveKit: LIVEKIT_API_KEY or LIVEKIT_API_SECRET holds only '
          'whitespace; tokens and webhooks need both.',
        )
      else if (livekit.apiKey.isNotEmpty && livekit.apiSecret.isEmpty)
        const ConfigIssue(
          ConfigIssueLevel.error,
          'LiveKit: LIVEKIT_API_KEY is set but LIVEKIT_API_SECRET is empty; '
          'tokens and webhooks need both.',
        )
      else if (livekit.apiKey.isEmpty || livekit.apiSecret.isEmpty)
        const ConfigIssue(
          ConfigIssueLevel.warning,
          'LiveKit: set LIVEKIT_API_KEY and LIVEKIT_API_SECRET before issuing '
          'tokens or calling the room service.',
        ),
    ];
  }

  @override
  String get key => 'livekit';

  @override
  Map<String, Object?> toMap() => {
    'url': url,
    'api_key': apiKey,
    'api_secret': apiSecret.isEmpty ? '' : '********',
  };
}

/// `withLivekit()` on the application builder.
extension LivekitApplicationBuilder on ApplicationBuilder {
  /// Adds LiveKit: [LivekitConfig] from `.env`, the [Livekit] facade and a
  /// [RoomServiceClient] through the application's HTTP client.
  ApplicationBuilder withLivekit() =>
      withConfig<LivekitConfig>(LivekitConfig.fromEnv)
          .withConfigCheck(LivekitConfig.check)
          .withBindings(
            (container) => container.singleton<RoomServiceClient>((c) {
              final config = c
                  .make<ConfigRepository>()
                  .section<LivekitConfig>();
              return RoomServiceClient(
                config.url,
                apiKey: config.apiKey,
                apiSecret: config.apiSecret,
                http: c.make<HttpClientFactory>(),
              );
            }),
          );
}

/// LiveKit from anywhere in a request, job or command.
abstract final class Livekit {
  /// The LiveKit settings of the current container.
  static LivekitConfig get config =>
      Container.current.make<ConfigRepository>().section<LivekitConfig>();

  /// The room service.
  static RoomServiceClient get rooms =>
      Container.current.make<RoomServiceClient>();

  /// A token signed with the configured key and secret.
  static LivekitToken token({
    String? identity,
    String? name,
    String? metadata,
    Map<String, String>? attributes,
    Duration ttl = const Duration(hours: 4),
    VideoGrant? video,
  }) {
    final config = Livekit.config;
    return LivekitToken(
      apiKey: config.apiKey,
      apiSecret: config.apiSecret,
      identity: identity,
      name: name,
      metadata: metadata,
      attributes: attributes,
      ttl: ttl,
      video: video,
    );
  }

  /// How long an event counts as being worked on when its request does not
  /// say how it ended (the process died, or the cache store was away).
  static const Duration _working = Duration(seconds: 30);

  /// The verified webhook of [request]; [LivekitWebhookException] (401)
  /// when it is not LiveKit's, older than [maxAge], without an id or a
  /// readable `created_at`, or already taken: the id of an event whose
  /// [request] was answered with less than 400 is remembered in the default
  /// cache store, or in the `process` store when each isolate has the default
  /// one for itself, while an event is accepted
  /// ([LivekitWebhookReceiver.acceptance]: [maxAge] plus twice the skew), so a
  /// captured webhook replayed inside the window is refused too. Several
  /// servers need a store they share, such as Redis.
  ///
  /// LiveKit sends a webhook again, under the same id, when it got a 5xx or
  /// no answer for it. While the first is being worked on, for 30 seconds at
  /// most, the second is a 503 with `Retry-After`, and LiveKit comes back.
  /// After an error (400 or more) the handler sees the event again, and should
  /// do no harm when it had done half of its work.
  static Future<LivekitWebhookEvent> webhook(
    Request request, {
    Duration? maxAge = const Duration(minutes: 5),
  }) async {
    final config = Livekit.config;
    final event = await LivekitWebhookReceiver(
      apiKey: config.apiKey,
      apiSecret: config.apiSecret,
      maxAge: maxAge,
    ).fromRequest(request);
    if (maxAge != null) {
      // The receiver refused an event without an id while maxAge is set.
      final store = Cache.store();
      final seen = store.store.scope == StateScope.isolate
          ? Cache.store('process')
          : store;
      final taken = 'livekit:webhook:${event.id}';
      // Two marks: one that the event is being worked on, a lock, which ends
      // by itself and is given back by its owner only, and one that it is done.
      final working = seen.lock('$taken:working', ttl: _working);
      final mine = await working.acquire();
      // Asked after the lock: its last owner wrote it before giving that back.
      if (await seen.has(taken)) {
        if (mine) {
          await working.release();
        }
        throw LivekitWebhookException(
          'Webhook ${event.id} was already received (a replay?).',
        );
      }
      if (!mine) {
        throw HttpException(
          503,
          'Webhook ${event.id} is being worked on.',
          headers: {'Retry-After': '${_working.inSeconds}'},
        );
      }
      Future<void> done() =>
          seen.put(taken, true, ttl: LivekitWebhookReceiver.acceptance(maxAge));
      final scope = Container.current.currentScope;
      if (scope == null) {
        await done();
        return event;
      }
      scope.onDispose(() async {
        // ignore: invalid_use_of_internal_member (asked for webhooks)
        if ((request.answeredStatus ?? 200) < 400) {
          await done();
        }
        await working.release();
      });
    }
    return event;
  }
}
