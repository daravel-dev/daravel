import 'package:daravel/daravel.dart';

/// The `PULSE_*` settings (the names Laravel Pulse uses where it has one).
final class PulseConfig implements ConfigSection {
  /// Pulse settings; usually from `.env` (`PULSE_*`).
  const PulseConfig({
    this.enabled = true,
    this.path = '/pulse',
    this.slowRequestThreshold = const Duration(seconds: 1),
    this.slowQueryThreshold = const Duration(seconds: 1),
    this.slowJobThreshold = const Duration(seconds: 1),
    this.queues = const ['default'],
    this.publishEvery = const Duration(seconds: 5),
    this.nPlusOneThreshold = 5,
    this.queryStormThreshold = 25,
    this.workQueryThreshold,
    this.poolWaitThreshold = const Duration(milliseconds: 20),
    this.parityDriftThreshold = 5,
    this.storage = 'process',
    this.storageConnection,
    this.storageAllowSqlite = false,
  });

  /// The values of [storage].
  static const List<String> storageDrivers = ['process', 'database'];

  /// The settings in `PULSE_*`.
  factory PulseConfig.fromEnv(Env env) => PulseConfig(
    storage: _storage(env.string('PULSE_STORAGE_DRIVER', 'process')),
    storageConnection: switch (env.maybeString('PULSE_DB_CONNECTION')) {
      null || '' => null,
      final name => name,
    },
    storageAllowSqlite: env.boolean('PULSE_STORAGE_ALLOW_SQLITE', false),
    enabled: env.boolean('PULSE_ENABLED', true),
    path: switch (env.maybeString('PULSE_PATH')?.trim().toLowerCase()) {
      null || '' || 'null' || '(null)' => '/pulse',
      _ => env.string('PULSE_PATH'),
    },
    slowRequestThreshold: Duration(
      milliseconds: env.integer('PULSE_SLOW_REQUESTS_THRESHOLD', 1000),
    ),
    slowQueryThreshold: Duration(
      milliseconds: env.integer('PULSE_SLOW_QUERIES_THRESHOLD', 1000),
    ),
    slowJobThreshold: Duration(
      milliseconds: env.integer('PULSE_SLOW_JOBS_THRESHOLD', 1000),
    ),
    nPlusOneThreshold: env.integer('PULSE_N_PLUS_ONE_THRESHOLD', 5),
    queryStormThreshold: env.integer('PULSE_QUERY_STORM_THRESHOLD', 25),
    workQueryThreshold: switch (env.maybeString('PULSE_WORK_QUERY_THRESHOLD')) {
      null || '' => null,
      _ => env.integer('PULSE_WORK_QUERY_THRESHOLD'),
    },
    poolWaitThreshold: Duration(
      milliseconds: env.integer('PULSE_POOL_WAIT_THRESHOLD', 20),
    ),
    parityDriftThreshold: env.integer('PULSE_PARITY_DRIFT_THRESHOLD', 5),
    queues: env.list('PULSE_QUEUES', const ['default']),
    publishEvery: Duration(
      seconds: env.integer('PULSE_PUBLISH_SECONDS', 5).clamp(1, 60),
    ),
  );

  static String _storage(String value) {
    final driver = value.trim().toLowerCase();
    if (driver.isEmpty) {
      return 'process';
    }
    if (!storageDrivers.contains(driver)) {
      throw ConfigException(
        'PULSE_STORAGE_DRIVER must be process or database, got "$value".',
      );
    }
    return driver;
  }

  /// Where the recorded data is kept (`PULSE_STORAGE_DRIVER`): `process`,
  /// the default, in each process, merged across its worker isolates and
  /// lost on a restart; `database`, in the tables of `CreatePulseTables`,
  /// written by every server, so that any dashboard shows them all and a
  /// restart keeps the history.
  final String storage;

  /// The connection of the `database` storage (`PULSE_DB_CONNECTION`, as
  /// Laravel Pulse's); the default connection when null.
  final String? storageConnection;

  /// Whether the `database` storage may be SQLite
  /// (`PULSE_STORAGE_ALLOW_SQLITE`): refused at boot otherwise, since a
  /// write waiting for SQLite's lock blocks its isolate.
  final bool storageAllowSqlite;

  /// `false` records nothing and answers 404 on every route
  /// (`PULSE_ENABLED`).
  final bool enabled;

  /// The dashboard's URL path (`PULSE_PATH`), unless `withPulse` is given
  /// one.
  final String path;

  /// Requests at least this slow are listed (`PULSE_SLOW_REQUESTS_THRESHOLD`,
  /// milliseconds).
  final Duration slowRequestThreshold;

  /// Queries at least this slow are listed (`PULSE_SLOW_QUERIES_THRESHOLD`).
  final Duration slowQueryThreshold;

  /// Jobs at least this slow are listed (`PULSE_SLOW_JOBS_THRESHOLD`).
  final Duration slowJobThreshold;

  /// The queues of the default connection whose size is shown
  /// (`PULSE_QUEUES`, comma separated).
  final List<String> queues;

  /// One statement this often in a request, a job, a scheduled task or a
  /// scope that the application names is listed as an N+1
  /// (`PULSE_N_PLUS_ONE_THRESHOLD`).
  final int nPlusOneThreshold;

  /// This many queries in one of these are listed as a storm, whatever they are
  /// (`PULSE_QUERY_STORM_THRESHOLD`).
  final int queryStormThreshold;

  /// From this many queries on, a job, a scheduled task or a scope that the
  /// application names is listed, in place of [nPlusOneThreshold] and
  /// [queryStormThreshold] (`PULSE_WORK_QUERY_THRESHOLD`); null: those two.
  final int? workQueryThreshold;

  /// Queries that waited this long for a connection are listed
  /// (`PULSE_POOL_WAIT_THRESHOLD`, in milliseconds).
  final Duration poolWaitThreshold;

  /// Drifts of one route in the period from which its row is marked, and the
  /// card with it (`PULSE_PARITY_DRIFT_THRESHOLD`). Daravel's own: Laravel
  /// Pulse has no shadow parity.
  final int parityDriftThreshold;

  /// How often a worker isolate sends what it recorded to the coordinator,
  /// under a supervisor (`PULSE_PUBLISH_SECONDS`).
  final Duration publishEvery;

  @override
  String get key => 'pulse';

  @override
  Map<String, Object?> toMap() => {
    'enabled': enabled,
    'path': path,
    'slow_requests_threshold_ms': slowRequestThreshold.inMilliseconds,
    'slow_queries_threshold_ms': slowQueryThreshold.inMilliseconds,
    'slow_jobs_threshold_ms': slowJobThreshold.inMilliseconds,
    'queues': queues,
    'publish_seconds': publishEvery.inSeconds,
    'n_plus_one_threshold': nPlusOneThreshold,
    'query_storm_threshold': queryStormThreshold,
    'work_query_threshold': workQueryThreshold,
    'pool_wait_threshold_ms': poolWaitThreshold.inMilliseconds,
    'parity_drift_threshold': parityDriftThreshold,
    'storage': storage,
    'storage_connection': storageConnection,
    'storage_allow_sqlite': storageAllowSqlite,
  };
}
