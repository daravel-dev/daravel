import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_session/daravel_session.dart';

import 'broadcasting.dart';
import 'client.dart';
import 'commands.dart';
import 'config.dart';
import 'events.dart';
import 'horizon_store.dart';
import 'limiters.dart';
import 'queue.dart';
import 'session.dart';
import 'store.dart';
import 'tiered.dart';

/// `withRedis()` on the application builder.
extension RedisApplicationBuilder on ApplicationBuilder {
  /// Adds Redis (or Valkey) to the application, chosen in `.env`:
  ///
  /// - `CACHE_STORE=redis`, `CACHE_LIMITER=redis`,
  ///   `QUEUE_UNIQUE_LOCK_STORE=redis`: [RedisStore] on the `cache`
  ///   connection (`REDIS_CACHE_DB`);
  /// - `CACHE_STORE=tiered`: [TieredStore], each isolate's memory in front
  ///   of Redis, kept exact by `CLIENT TRACKING`;
  /// - `QUEUE_CONNECTION=redis`: [RedisQueue] on the `default` connection
  ///   (`QUEUE_REDIS_ENGINE=stream` for a stream with a consumer group);
  /// - `REDIS_MODE` (or a `redis+sentinel://` / `redis+cluster://`
  ///   `REDIS_URL`): Sentinel or Redis Cluster;
  /// - `REVERB_SCALING_ENABLED=true` with `REVERB_SCALING_DRIVER=redis`:
  ///   broadcasting servers share channels through Redis Pub/Sub;
  /// - `SESSION_DRIVER=redis` with `withSession()` (`daravel_session`):
  ///   sessions in Redis with Laravel's key layout
  ///   ([redisSessionHandler]);
  /// - the [Redis] facade, a `redis` readiness check on `/up/ready`, and
  ///   a boot warning when a public host is reached without TLS.
  ///
  /// Nothing connects until something uses Redis.
  ///
  /// The check is critical, so that `/up/ready` fails with it, when requests
  /// are authenticated through Redis ([RedisConfig.healthCritical]).
  ApplicationBuilder withRedis() => withConfig<RedisConfig>(RedisConfig.fromEnv)
      .withConfigCheck(RedisConfig.check)
      .withConfigCheck(checkRedisSessions)
      .withBindings((container) {
        container
          ..singleton<RedisManager>(
            (c) =>
                RedisManager(c.make<ConfigRepository>().section<RedisConfig>()),
          )
          // Whichever of withSession() and withRedis() comes first.
          ..resolving<SessionManager>(
            (sessions, c) => sessions.extend(
              'redis',
              (session) => redisSessionHandler(c, session),
            ),
          )
          // HORIZON_STORE=redis, whichever of withHorizon() and withRedis()
          // comes first.
          ..resolving<HorizonStoreDrivers>(
            (drivers, c) => drivers.extend('redis', _horizonStore),
          );
      })
      .withCacheStore('redis', _redisStore)
      .withCacheStore('tiered', (c) {
        final redis = c.make<ConfigRepository>().section<RedisConfig>();
        // The tiered store puts CACHE_PREFIX before its keys and locks as it is
        // on every version, so a flush has to look for them without the `:`.
        final shared = _redisStore(c, laravelCompat: 11);
        return TieredStore(
          RedisStore(
            shared.client,
            lockClient: shared.lockClient,
            prefix: '${redis.prefix}tiered:',
            flushPrefix: shared.flushPrefix,
            serializer: redis.serializer,
            laravelCompat: shared.laravelCompat,
          ),
          shared: shared,
          maxKeys: redis.tieredMaxKeys,
          maxAge: redis.tieredTtl,
        );
      })
      .withQueueDriver('redis', (c) {
        final config = c.make<ConfigRepository>();
        final redis = config.section<RedisConfig>();
        return RedisQueue(
          c.make<RedisManager>().connection(),
          prefix: redis.prefix,
          namespace: redis.queueNamespace,
          retryAfter: config.section<QueueConfig>().retryAfter,
          engine: redis.queueEngine,
          logger: c.make<Logger>(),
        );
      })
      .withBroadcastScaling('redis', (c, broadcasting, server) {
        final redis = c.make<ConfigRepository>().section<RedisConfig>();
        final client = c.make<RedisManager>().connection();
        final state = RedisChannelState(
          client,
          server: server,
          worker: Isolate.current.debugName,
          prefix: redis.prefix,
        );
        return (
          state: state,
          relay: RedisBroadcastRelay(
            client,
            state: state,
            prefix: redis.prefix,
          ),
        );
      })
      .withHealthChecks(const [_RedisHealthCheck()])
      // After what still writes to it (Horizon's last records), whichever of
      // the two comes first in the builder.
      .withShutdown((c) async {
        // Nothing would close one opened from here on, also by a manager
        // made only then.
        c.extend<RedisManager>(
          (manager, _) =>
              manager..refuseConnections('the application has shut down'),
        );
        await c.resolved<RedisManager>()?.close();
      }, phase: ShutdownPhase.close);
}

/// `PING` on the default connection, and on those that requests are
/// authenticated through, which may be other servers.
final class _RedisHealthCheck
    implements LeveledHealthCheck, AdvisingHealthCheck {
  const _RedisHealthCheck();

  @override
  String get name => 'redis';

  @override
  Future<HealthResult> check() async {
    final watch = Stopwatch()..start();
    Iterable<RedisClient> authenticating;
    try {
      authenticating = _authenticating(Container.current);
    } on Object {
      // They cannot be told: [critical] throws too, and counts as true.
      authenticating = const [];
    }
    await Future.wait([
      for (final client in {Redis.connection(), ...authenticating})
        client.command(['PING']),
    ]);
    return HealthResult.ok({'ms': watch.elapsedMicroseconds / 1000});
  }

  @override
  bool get critical {
    final container = Container.current;
    return container
            .make<ConfigRepository>()
            .section<RedisConfig>()
            .healthCritical ??
        _authenticating(container).isNotEmpty;
  }

  /// A Redis that is full deletes keys when its `maxmemory-policy` lets it,
  /// whatever they are: told where one holds what nobody can bring back.
  @override
  Future<List<({String title, String detail})>> advice() async {
    final found = <({String title, String detail})>[];
    for (final MapEntry(key: client, value: holds) in _holding(
      Container.current,
    ).entries) {
      final policies = <String>{};
      for (final master in await client.masterClients()) {
        final info = parseRedisInfo(await master.command(['INFO', 'memory']));
        final policy = info['maxmemory_policy'];
        // Without a limit it is never full.
        if (policy != null &&
            policy != 'noeviction' &&
            info['maxmemory'] != '0') {
          policies.add(policy);
        }
      }
      if (policies.every((policy) => policy.startsWith('volatile-'))) {
        holds.remove(_jobs); // No key of a queue expires.
      }
      if (policies.isNotEmpty && holds.isNotEmpty) {
        found.add((
          title:
              'Redis ${client.config.redacted} holds ${holds.join(' and ')} '
              'and may delete them (maxmemory-policy ${policies.join(', ')})',
          detail:
              'Once its maxmemory is reached it evicts keys without a word: a '
              'job never runs, a user is logged out, a lock is free while its '
              'holder works. Set maxmemory-policy noeviction there, and keep '
              'a cache that may be evicted on a Redis of its own.',
        ));
      }
    }
    return found;
  }
}

const String _jobs = 'queued jobs';

/// The connections that hold queued jobs, sessions or locks, and which.
Map<RedisClient, Set<String>> _holding(Container container) {
  final config = container.make<ConfigRepository>();
  final cache = container.make<CacheManager>();
  final holding = <RedisClient, Set<String>>{};
  void add(RedisClient client, String what) =>
      (holding[client] ??= {}).add(what);

  if (container.make<QueueManager>().connection() case final RedisQueue queue) {
    add(queue.client, _jobs);
  }
  if (config.hasSection<SessionConfig>()) {
    if (_sessionClient(container) case final client?) {
      add(client, 'sessions');
    }
  }
  for (final name in {null, config.section<QueueConfig>().uniqueLockStore}) {
    switch (cache.store(name).store) {
      case final RedisStore store:
        add(store.lockClient, 'locks');
      case final TieredStore store:
        add(store.shared.lockClient, 'locks');
    }
  }
  return holding;
}

/// The values' connection of [store], when it is one in Redis.
RedisClient? _clientOf(CacheStore store) => switch (store) {
  RedisStore() => store.client,
  TieredStore() => store.shared.client,
  _ => null,
};

/// The connection that sessions are kept on, when they are in Redis.
RedisClient? _sessionClient(Container container) {
  final session = container.make<ConfigRepository>().section<SessionConfig>();
  return switch (session.driver) {
    'redis' => container.make<RedisManager>().connection(
      session.connection ?? 'default',
    ),
    'cache' => _clientOf(
      container.make<CacheManager>().store(session.store).store,
    ),
    _ => null,
  };
}

/// The connections without which a request cannot tell who sent it: its
/// session, or the JWT ids that were revoked, are there. A queue in Redis
/// is no reason: only the requests that push a job fail.
Set<RedisClient> _authenticating(Container container) {
  final config = container.make<ConfigRepository>();
  final clients = <RedisClient>{};
  if (config.hasSection<SessionConfig>()) {
    clients.addAll([?_sessionClient(container)]);
  }
  final auth = container.make<AuthManager>();
  for (final guard in auth.guardNames.map(auth.guard)) {
    if (guard is JwtGuard) {
      if (guard.denylist case final CacheJwtDenylist denylist) {
        clients.addAll([?_clientOf(denylist.store)]);
      }
    }
  }
  return clients;
}

/// `HORIZON_STORE=redis`: on `HORIZON_STORE_CONNECTION` (the default
/// connection when unset), after `REDIS_PREFIX`.
HorizonStore _horizonStore(Container c) {
  final config = c.make<ConfigRepository>();
  final horizon = config.section<HorizonConfig>();
  return RedisHorizonStore(
    c.make<RedisManager>().connection(horizon.storeConnection ?? 'default'),
    prefix: config.section<RedisConfig>().prefix,
    retention: horizon.trim.completed,
    failedRetention: horizon.trim.failed,
    monitoredRetention: horizon.trim.monitored,
    maxPerStatus: horizon.storeMaxPerStatus,
    appMetrics: c.make<AppMetrics>(),
    logger: c.make<Logger>(),
  );
}

RedisStore _redisStore(Container c, {int? laravelCompat}) {
  final config = c.make<ConfigRepository>();
  final redis = config.section<RedisConfig>();
  final manager = c.make<RedisManager>();
  return RedisStore(
    manager.connection('cache'),
    lockClient: manager.connection(redis.lockConnection),
    prefix: redis.prefix,
    flushPrefix: config.section<CacheConfig>().prefix,
    serializer: redis.serializer,
    laravelCompat: laravelCompat,
  );
}

/// Redis from anywhere in a request, job or command (`Illuminate\Redis`).
abstract final class Redis {
  /// The Redis manager of the current container.
  static RedisManager get manager => Container.current.make<RedisManager>();

  /// The client of connection [name] (`default`, `cache`).
  static RedisClient connection([String name = 'default']) =>
      manager.connection(name);

  /// Any command: `Redis.command(['HSET', 'user:7', 'name', 'Ana'])`.
  static Future<Object?> command(List<Object?> args) =>
      connection().command(args);

  /// The string at [key] on the default connection.
  static Future<String?> get(String key) => connection().get(key);

  /// Sets [key] to [value], expiring after [ttl] when given.
  static Future<bool> set(String key, Object value, {Duration? ttl}) =>
      connection().set(key, value, ttl: ttl);

  /// Deletes [keys] and returns how many existed.
  static Future<int> del(List<String> keys) => connection().del(keys);

  /// Runs a Lua script.
  static Future<Object?> eval(
    RedisScript script, {
    List<String> keys = const [],
    List<Object?> args = const [],
  }) => connection().eval(script, keys: keys, args: args);

  /// Publishes a message on a channel and returns how many received it.
  static Future<int> publish(
    String channel,
    String message, {
    bool sharded = false,
  }) => connection().publish(channel, message, sharded: sharded);

  /// Subscribes to channels; listen to the result's messages.
  static RedisSubscription subscribe(
    List<String> channels, {
    bool pattern = false,
    bool sharded = false,
  }) => connection().subscribe(channels, pattern: pattern, sharded: sharded);

  /// `REDIS_PREFIX`, which Laravel's connection puts before a limiter's
  /// name.
  static String get _prefix =>
      Container.current.make<ConfigRepository>().section<RedisConfig>().prefix;

  /// At most n runs per period, shared with Laravel's `Redis::throttle` of
  /// the same name: `Redis.throttle('api').allow(10).every(...).then(...)`.
  static RedisThrottleBuilder throttle(
    String name, {
    String connection = 'default',
  }) => RedisThrottleBuilder(Redis.connection(connection), '$_prefix$name');

  /// Server-sent events of [channel] that a client coming back with
  /// `Last-Event-ID` resumes: `Response.sse(Redis.events('orders').since(request))`.
  static RedisEventStream events(
    String channel, {
    String connection = 'default',
    int maxLength = 1000,
  }) => RedisEventStream(
    Redis.connection(connection),
    '${_prefix}sse:$channel',
    maxLength: maxLength,
  );

  /// At most n at a time, shared with Laravel's `Redis::funnel`:
  /// `Redis.funnel('imports').limit(3).then(...)`.
  static RedisFunnelBuilder funnel(
    String name, {
    String connection = 'default',
  }) => RedisFunnelBuilder(Redis.connection(connection), '$_prefix$name');
}
