import 'dart:io';

import 'package:daravel/daravel.dart';

import 'queue.dart';
import 'serializer.dart';

/// How a connection finds its server (`REDIS_MODE`).
enum RedisMode {
  /// One server at [RedisConnectionConfig.host].
  standalone,

  /// The master that Sentinel reports for
  /// [RedisConnectionConfig.sentinelService], found again after a
  /// failover.
  sentinel,

  /// A Redis Cluster: each key goes to the master of its hash slot.
  cluster,
}

/// A server's address.
typedef RedisNode = ({String host, int port});

/// One Redis (or Valkey) server and database, or the Sentinels or Cluster
/// nodes that lead to them ([mode]).
final class RedisConnectionConfig {
  /// One Redis connection's settings.
  const RedisConnectionConfig({
    this.host = '127.0.0.1',
    this.port = 6379,
    this.username,
    this.password,
    this.database = 0,
    this.tls = false,
    this.commandTimeout = const Duration(seconds: 1),
    this.connectTimeout = const Duration(seconds: 2),
    this.maxInFlight = 1024,
    this.mode = RedisMode.standalone,
    this.nodes = const [],
    this.sentinelService = 'mymaster',
    this.sentinelUsername,
    this.sentinelPassword,
  });

  /// `REDIS_URL` (`redis://user:pass@host:port/db`, `rediss://` for TLS),
  /// else `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`, `REDIS_PASSWORD`
  /// and [database] (`REDIS_DB`), as Laravel's `config/database.php` reads
  /// them.
  factory RedisConnectionConfig.fromEnv(Env env, {int? database}) {
    final timeouts = (
      command: env.duration(
        'REDIS_COMMAND_TIMEOUT',
        const Duration(seconds: 1),
      ),
      connect: env.duration(
        'REDIS_CONNECT_TIMEOUT',
        const Duration(seconds: 2),
      ),
      inFlight: env.integer('REDIS_MAX_IN_FLIGHT', 1024),
    );
    final sentinel = (
      username: _orNull(env, 'REDIS_SENTINEL_USERNAME'),
      password: _orNull(env, 'REDIS_SENTINEL_PASSWORD'),
    );
    final url = _orNull(env, 'REDIS_URL');
    if (url != null && url.isNotEmpty) {
      final parsed = RedisConnectionConfig.fromUrl(url);
      return parsed.copyWith(
        database: parsed.mode == RedisMode.cluster
            ? 0
            : database ?? parsed.database,
        commandTimeout: timeouts.command,
        connectTimeout: timeouts.connect,
        maxInFlight: timeouts.inFlight,
        sentinelUsername: sentinel.username,
        sentinelPassword: sentinel.password,
      );
    }
    final mode = switch (env.string('REDIS_MODE', 'standalone')) {
      'standalone' => RedisMode.standalone,
      'sentinel' => RedisMode.sentinel,
      'cluster' => RedisMode.cluster,
      final other => throw ConfigException(
        'REDIS_MODE must be standalone, sentinel or cluster (got $other).',
      ),
    };
    final host = switch (_orNull(env, 'REDIS_HOST')?.trim()) {
      null || '' => '127.0.0.1',
      final name => name,
    };
    final port = env.integer('REDIS_PORT', 6379);
    final nodes = switch (env.maybeString('REDIS_NODES')) {
      final String list when list.trim().isNotEmpty => _nodes(
        list,
        mode == RedisMode.sentinel ? 26379 : 6379,
      ),
      _ =>
        mode == RedisMode.standalone
            ? const <RedisNode>[]
            : [(host: host, port: port)],
    };
    return RedisConnectionConfig(
      host: nodes.isEmpty ? host : nodes.first.host,
      port: nodes.isEmpty ? port : nodes.first.port,
      username: _orNull(env, 'REDIS_USERNAME'),
      password: _orNull(env, 'REDIS_PASSWORD'),
      database: mode == RedisMode.cluster
          ? 0
          : database ?? env.integer('REDIS_DB', 0),
      tls: env.boolean('REDIS_TLS', false),
      commandTimeout: timeouts.command,
      connectTimeout: timeouts.connect,
      maxInFlight: timeouts.inFlight,
      mode: mode,
      nodes: nodes,
      sentinelService: env.string('REDIS_SENTINEL_SERVICE', 'mymaster'),
      sentinelUsername: sentinel.username,
      sentinelPassword: sentinel.password,
    );
  }

  /// `host:port,host:port` (`[::1]:6379` for IPv6).
  static List<RedisNode> _nodes(String list, int defaultPort) => [
    for (final part in list.split(','))
      if (part.trim() case final String node when node.isNotEmpty)
        switch (RegExp(r'^\[([^\]]+)\](?::(\d+))?$|^([^:]+)(?::(\d+))?$')
            .firstMatch(node)) {
          final RegExpMatch m => (
            host: m[1] ?? m[3]!,
            port: int.parse(m[2] ?? m[4] ?? '$defaultPort'),
          ),
          null => throw ConfigException('Invalid Redis node [$node].'),
        },
  ];

  /// `redis://[user:password@]host[:port][/database]`; `rediss://` turns
  /// TLS on. Sentinel and Cluster list their nodes:
  /// `redis+sentinel://[user:password@]host:26379,host:26379/service[/database]`
  /// and `redis+cluster://[user:password@]host:6379,host:6379`, the
  /// credentials being the data servers' (`REDIS_SENTINEL_PASSWORD` is the
  /// Sentinels').
  ///
  /// A malformed URL throws a [ConfigException] that quotes it only with
  /// its password masked (`redactUrlPassword`; a lone `secret@` counts as
  /// the password, as Redis reads it).
  factory RedisConnectionConfig.fromUrl(String url) {
    try {
      return RedisConnectionConfig._fromUrl(url);
    } on FormatException {
      throw ConfigException(
        'Malformed REDIS_URL: '
        '"${redactUrl(url, loneUserIsPassword: true)}".',
      );
    } on ArgumentError {
      // Uri.decodeComponent's malformed escapes, substring ranges.
      throw ConfigException(
        'Malformed REDIS_URL: '
        '"${redactUrl(url, loneUserIsPassword: true)}".',
      );
    }
  }

  factory RedisConnectionConfig._fromUrl(String url) {
    final scheme = url.contains('://')
        ? url.substring(0, url.indexOf('://'))
        : '';
    if (scheme.endsWith('+sentinel') || scheme.endsWith('+cluster')) {
      return RedisConnectionConfig._multi(url, scheme);
    }
    final uri = Uri.parse(url);
    if (uri.scheme != 'redis' && uri.scheme != 'rediss') {
      throw ConfigException(
        'REDIS_URL must start with redis:// or rediss:// (got ${uri.scheme}).',
      );
    }
    final user = uri.userInfo.split(':');
    final path = uri.path.replaceFirst('/', '');
    return RedisConnectionConfig(
      host: uri.host.isEmpty ? '127.0.0.1' : uri.host,
      port: uri.hasPort ? uri.port : 6379,
      username: user.length > 1 && user.first.isNotEmpty
          ? Uri.decodeComponent(user.first)
          : null,
      password: _password(user),
      database: path.isEmpty ? 0 : int.parse(path),
      tls: uri.scheme == 'rediss',
    );
  }

  factory RedisConnectionConfig._multi(String url, String scheme) {
    final sentinel = scheme.endsWith('+sentinel');
    if (scheme != 'redis+sentinel' &&
        scheme != 'rediss+sentinel' &&
        scheme != 'redis+cluster' &&
        scheme != 'rediss+cluster') {
      throw ConfigException('Unsupported Redis URL scheme [$scheme].');
    }
    final rest = url.substring(scheme.length + 3);
    final slash = rest.indexOf('/');
    final authority = slash < 0 ? rest : rest.substring(0, slash);
    final path = slash < 0 ? '' : rest.substring(slash + 1);
    final at = authority.lastIndexOf('@');
    final user = at < 0
        ? const <String>[]
        : authority.substring(0, at).split(':');
    final nodes = _nodes(
      at < 0 ? authority : authority.substring(at + 1),
      sentinel ? 26379 : 6379,
    );
    if (nodes.isEmpty) {
      throw ConfigException('REDIS_URL lists no $scheme nodes.');
    }
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    if (sentinel && segments.isEmpty) {
      throw const ConfigException(
        'A redis+sentinel:// URL names its service: '
        'redis+sentinel://host:26379/mymaster.',
      );
    }
    return RedisConnectionConfig(
      host: nodes.first.host,
      port: nodes.first.port,
      username: user.length > 1 && user.first.isNotEmpty
          ? Uri.decodeComponent(user.first)
          : null,
      password: _password(user),
      database: sentinel && segments.length > 1 ? int.parse(segments[1]) : 0,
      tls: scheme.startsWith('rediss'),
      mode: sentinel ? RedisMode.sentinel : RedisMode.cluster,
      nodes: nodes,
      sentinelService: sentinel
          ? Uri.decodeComponent(segments.first)
          : 'mymaster',
    );
  }

  /// This configuration with the given fields replaced.
  RedisConnectionConfig copyWith({
    int? database,
    Duration? commandTimeout,
    Duration? connectTimeout,
    int? maxInFlight,
    String? sentinelUsername,
    String? sentinelPassword,
  }) => RedisConnectionConfig(
    host: host,
    port: port,
    username: username,
    password: password,
    database: database ?? this.database,
    tls: tls,
    commandTimeout: commandTimeout ?? this.commandTimeout,
    connectTimeout: connectTimeout ?? this.connectTimeout,
    maxInFlight: maxInFlight ?? this.maxInFlight,
    mode: mode,
    nodes: nodes,
    sentinelService: sentinelService,
    sentinelUsername: sentinelUsername ?? this.sentinelUsername,
    sentinelPassword: sentinelPassword ?? this.sentinelPassword,
  );

  /// One server of a Sentinel or Cluster setup ([sentinel]: a Sentinel
  /// itself, with the Sentinels' credentials), reached directly.
  RedisConnectionConfig node(String host, int port, {bool sentinel = false}) =>
      RedisConnectionConfig(
        host: host,
        port: port,
        username: sentinel ? sentinelUsername : username,
        password: sentinel ? sentinelPassword : password,
        database: sentinel || mode == RedisMode.cluster ? 0 : database,
        tls: tls,
        commandTimeout: commandTimeout,
        connectTimeout: connectTimeout,
        maxInFlight: maxInFlight,
      );

  /// The host (`REDIS_HOST`).
  final String host;

  /// The port (`REDIS_PORT`, 6379).
  final int port;

  /// The ACL user name (`REDIS_USERNAME`).
  final String? username;

  /// The password (`REDIS_PASSWORD`).
  final String? password;

  /// The database number (`REDIS_DB`).
  final int database;

  /// Whether TLS is used (`rediss://`).
  final bool tls;

  /// One node, a sentinel set, or a cluster.
  final RedisMode mode;

  /// The Sentinels ([RedisMode.sentinel]) or the Cluster nodes to start
  /// from ([RedisMode.cluster]): `REDIS_NODES`, or the URL's hosts.
  final List<RedisNode> nodes;

  /// The master's name at the Sentinels (`REDIS_SENTINEL_SERVICE`).
  final String sentinelService;

  /// The Sentinels' own credentials (`REDIS_SENTINEL_USERNAME`,
  /// `REDIS_SENTINEL_PASSWORD`), when they require one.
  final String? sentinelUsername;

  /// The password of the sentinels.
  final String? sentinelPassword;

  /// The longest a command may wait for its reply (`REDIS_COMMAND_TIMEOUT`).
  final Duration commandTimeout;

  /// How long to wait for a connection.
  final Duration connectTimeout;

  /// Commands that may wait for replies on one connection
  /// (`REDIS_MAX_IN_FLIGHT`).
  final int maxInFlight;

  /// The connection without its password, for logs and errors.
  String get redacted {
    final credentials =
        '${username == null ? '' : '$username:'}'
        '${password == null ? '' : '********@'}';
    final scheme = tls ? 'rediss' : 'redis';
    final hosts = [for (final n in nodes) '${n.host}:${n.port}'].join(',');
    return switch (mode) {
      RedisMode.standalone => '$scheme://$credentials$host:$port/$database',
      RedisMode.sentinel =>
        '$scheme+sentinel://$credentials$hosts/$sentinelService/$database',
      RedisMode.cluster => '$scheme+cluster://$credentials$hosts',
    };
  }

  /// Whether every server this connection reaches is on this machine or a
  /// private network: no TLS needed.
  bool get isPrivateHost =>
      nodes.isEmpty ? _isPrivate(host) : nodes.every((n) => _isPrivate(n.host));

  static bool _isPrivate(String host) {
    if (host == 'localhost' || !host.contains('.')) {
      return true; // a loopback name or a container / service name
    }
    final address = InternetAddress.tryParse(host);
    if (address == null) {
      return host.endsWith('.local') || host.endsWith('.internal');
    }
    if (address.isLoopback || address.isLinkLocal) {
      return true;
    }
    final bytes = address.rawAddress;
    return address.type == InternetAddressType.IPv4 &&
        (bytes[0] == 10 ||
            (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] < 32) ||
            (bytes[0] == 192 && bytes[1] == 168));
  }

  /// The settings as a map; the passwords are included, so never log it.
  Map<String, Object?> toMap() => {
    'host': host,
    'port': port,
    'username': username,
    'password': password == null ? null : '********',
    'database': database,
    'tls': tls,
    'command_timeout_ms': commandTimeout.inMilliseconds,
    'mode': mode.name,
    if (nodes.isNotEmpty)
      'nodes': [for (final n in nodes) '${n.host}:${n.port}'],
    if (mode == RedisMode.sentinel) 'sentinel_service': sentinelService,
  };

  @override
  String toString() => redacted;
}

/// `config/database.php`'s `redis` section: the `default` connection
/// (queues, broadcasting, the facade) and the `cache` one (`REDIS_CACHE_DB`,
/// 1 by default, so `cache:clear` never touches queued jobs).
final class RedisConfig implements ConfigSection {
  /// The Redis settings: every connection and the store options.
  const RedisConfig({
    this.connections = const {
      'default': RedisConnectionConfig(),
      'cache': RedisConnectionConfig(database: 1),
    },
    this.prefix = 'daravel-database-',
    this.queueNamespace = 'daravel',
    this.lockConnection = 'default',
    this.queueEngine = RedisQueueEngine.list,
    this.serializer = RedisSerializer.json,
    this.tieredMaxKeys = 10000,
    this.tieredTtl = const Duration(seconds: 60),
    this.healthCritical,
  });

  /// The settings in `REDIS_*`.
  factory RedisConfig.fromEnv(Env env) {
    final app = env.string('APP_NAME', 'daravel');
    return RedisConfig(
      connections: {
        'default': RedisConnectionConfig.fromEnv(env),
        'cache': RedisConnectionConfig.fromEnv(
          env,
          database: env.integer('REDIS_CACHE_DB', 1),
        ),
      },
      // Laravel 12's default: Str::slug(APP_NAME).'-database-'.
      prefix: env.string(
        'REDIS_PREFIX',
        '${app.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '')}-database-',
      ),
      queueNamespace: env.string('QUEUE_REDIS_NAMESPACE', 'daravel'),
      lockConnection: env.string('REDIS_CACHE_LOCK_CONNECTION', 'default'),
      queueEngine: _choice(
        env,
        'QUEUE_REDIS_ENGINE',
        RedisQueueEngine.values,
        RedisQueueEngine.list,
      ),
      serializer: _choice(
        env,
        'REDIS_SERIALIZER',
        RedisSerializer.values,
        RedisSerializer.json,
      ),
      tieredMaxKeys: env.integer('REDIS_TIERED_MAX_KEYS', 10000),
      tieredTtl: env.duration('REDIS_TIERED_TTL', const Duration(seconds: 60)),
      healthCritical: env.string('REDIS_HEALTH_CRITICAL', '').trim().isEmpty
          ? null
          : env.boolean('REDIS_HEALTH_CRITICAL'),
    );
  }

  static T _choice<T extends Enum>(
    Env env,
    String name,
    List<T> values,
    T fallback,
  ) {
    final value = env.string(name, fallback.name);
    for (final option in values) {
      if (option.name == value) {
        return option;
      }
    }
    throw ConfigException(
      '$name must be ${values.map((v) => v.name).join(' or ')} (got $value).',
    );
  }

  /// The connections by name (`default`, `cache`...).
  final Map<String, RedisConnectionConfig> connections;

  /// Whether `/up/ready` fails while Redis is down
  /// (`REDIS_HEALTH_CRITICAL`). Null, the default: when requests are
  /// authenticated through Redis, by sessions in it (the `redis` driver, or
  /// `cache` on a Redis store) or by a JWT guard whose denylist is in it.
  final bool? healthCritical;

  /// Put before every key (`REDIS_PREFIX`, Laravel's `<app>-database-`).
  final String prefix;

  /// Where cache locks live (`REDIS_CACHE_LOCK_CONNECTION`): the `default`
  /// connection, as Laravel's `lock_connection`, so both see one lock.
  final String lockConnection;

  /// The queues' own part of the key space (`QUEUE_REDIS_NAMESPACE`), apart
  /// from Laravel's `queues:` (whose workers could not run Daravel jobs).
  final String queueNamespace;

  /// How queues keep their jobs (`QUEUE_REDIS_ENGINE`: `list`, `stream`).
  final RedisQueueEngine queueEngine;

  /// How cached values that are not numbers are written
  /// (`REDIS_SERIALIZER`: `json`, or `php` to share them with Laravel).
  final RedisSerializer serializer;

  /// The `tiered` store's L1: entries per isolate (`REDIS_TIERED_MAX_KEYS`)
  /// and their longest life (`REDIS_TIERED_TTL`).
  final int tieredMaxKeys;

  /// How long the tiered store's local copy is trusted.
  final Duration tieredTtl;

  /// The connection [name].
  RedisConnectionConfig connection([String name = 'default']) =>
      connections[name] ??
      (throw ConfigException('Redis connection [$name] is not configured.'));

  /// Refuses limits with which every command fails, and warns when a
  /// connection to a public host goes without TLS.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final redis = config.section<RedisConfig>();
    return [
      // Each command would fail with words that do not name the setting.
      for (final most in {
        for (final c in redis.connections.values) c.maxInFlight,
      }.where((most) => most < 1))
        ConfigIssue(
          ConfigIssueLevel.error,
          'REDIS_MAX_IN_FLIGHT must be 1 or more, got $most.',
        ),
      for (final limit in {
        for (final c in redis.connections.values) c.connectTimeout,
      }.where((limit) => limit <= Duration.zero))
        ConfigIssue(
          ConfigIssueLevel.error,
          'REDIS_CONNECT_TIMEOUT must be more than 0, got '
          '${limit.inSeconds}.',
        ),
      for (final MapEntry(key: name, value: connection)
          in redis.connections.entries)
        if (!connection.tls && !connection.isPrivateHost)
          ConfigIssue(
            ConfigIssueLevel.warning,
            'Redis connection [$name] reaches ${connection.host} without TLS; '
            'use rediss:// or REDIS_TLS=true outside a private network.',
          ),
      if (_flushTakesJobs(config))
        ConfigIssue(
          ConfigIssueLevel.warning,
          'cache:clear deletes queued jobs: the cache and the queue are in '
          'one Redis database, and keys of the queue '
          '(${redis.queueNamespace}:...) begin with CACHE_PREFIX '
          '("${config.section<CacheConfig>().prefix}"). Set a CACHE_PREFIX '
          'that they do not begin with'
          '${redis.connection('cache').mode == RedisMode.cluster ? '' : ', or another REDIS_CACHE_DB than REDIS_DB'}.',
        ),
    ];
  }

  /// Whether a flush of the cache, which deletes what begins with the cache's
  /// prefix, meets the keys of the queue.
  static bool _flushTakesJobs(ConfigRepository config) {
    if (!config.hasSection<CacheConfig>() ||
        !config.hasSection<QueueConfig>()) {
      return false;
    }
    final redis = config.section<RedisConfig>();
    final cache = config.section<CacheConfig>();
    final jobs = redis.connection();
    final values = redis.connection('cache');
    if (cache.defaultStore != 'redis' ||
        config.section<QueueConfig>().defaultConnection != 'redis' ||
        jobs.mode != RedisMode.cluster && jobs.database != values.database) {
      return false;
    }
    // `RedisStore.shapePrefix`.
    final compat = config.hasSection<AppConfig>()
        ? config.section<AppConfig>().laravelCompat
        : AppConfig.defaultLaravelCompat;
    final prefix = cache.prefix.isNotEmpty && compat <= 10
        ? '${cache.prefix}:'
        : cache.prefix;
    final engine = redis.queueEngine == RedisQueueEngine.stream
        ? 'stream'
        : 'queue';
    final jobKeys = '${redis.queueNamespace}:$engine:{';
    // Or the keys of one queue, when the prefix goes on into its name.
    return jobKeys.startsWith(prefix) || prefix.startsWith(jobKeys);
  }

  @override
  String get key => 'redis';

  @override
  Map<String, Object?> toMap() => {
    'prefix': prefix,
    'queue_namespace': queueNamespace,
    'lock_connection': lockConnection,
    'queue_engine': queueEngine.name,
    'serializer': serializer.name,
    'tiered_max_keys': tieredMaxKeys,
    'tiered_ttl_ms': tieredTtl.inMilliseconds,
    'health_critical': healthCritical,
    'connections': {
      for (final MapEntry(key: name, value: connection) in connections.entries)
        name: connection.toMap(),
    },
  };
}

/// The password of a URL's user info split at `:`: everything after the
/// first `:`, joined again (a password may hold `:`, as
/// `ConnectionConfig` reads `DB_URL`), or the lone part, which Redis
/// reads as the password (`redis://secret@host`); `null` for none.
String? _password(List<String> user) => switch (user) {
  [] => null,
  [final String lone] => lone.isEmpty ? null : Uri.decodeComponent(lone),
  [_, ...final rest] => Uri.decodeComponent(rest.join(':')),
};

/// The value of [key], or null where `env()` of Laravel reads none: its
/// `.env.example` has `REDIS_PASSWORD=null`.
String? _orNull(Env env, String key) => switch (env.maybeString(key)) {
  final value? when !_nulls.contains(value.toLowerCase()) => value,
  _ => null,
};

const _nulls = {'null', '(null)'};
