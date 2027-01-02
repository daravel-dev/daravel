import 'package:daravel/daravel.dart';

/// A supervisor's name (`supervisor-1`), as in `config/horizon.php`.
extension type const SupervisorName(String value) implements String {}

/// A queue's name (`default`).
extension type const QueueName(String value) implements String {}

/// How a supervisor spreads its workers over its queues (Horizon's
/// `balance`).
enum BalanceStrategy {
  /// Every worker polls every queue, in priority order
  /// (`queue:work --queue=a,b`).
  off,

  /// `maxProcesses` workers, split evenly between the queues.
  simple,

  /// Workers follow the load ([AutoScalingStrategy]).
  auto,
}

/// What `BalanceStrategy.auto` sizes the pool by (Horizon's
/// `autoScalingStrategy`).
enum AutoScalingStrategy {
  /// Enough workers to drain the backlog within the queue's wait threshold
  /// and serve what arrives (Little's law, on smoothed rates).
  time,

  /// One worker per `HORIZON_JOBS_PER_PROCESS` waiting jobs.
  size,
}

/// One supervisor: a pool of worker isolates on some queues of one
/// connection (an entry of `defaults` in `config/horizon.php`).
final class SupervisorPlan {
  /// A supervisor named [name].
  const SupervisorPlan({
    required this.name,
    this.connection,
    this.queues = const [QueueName('default')],
    this.balance = BalanceStrategy.auto,
    this.autoScalingStrategy = AutoScalingStrategy.time,
    this.minProcesses = 1,
    this.maxProcesses = 1,
    this.balanceMaxShift = 1,
    this.balanceCooldown = const Duration(seconds: 3),
    this.maxTime,
    this.maxJobs,
    this.tries,
    this.backoff,
    this.timeout,
    this.sleep = const Duration(seconds: 3),
    this.force = false,
    this.nice = 0,
  });

  /// The supervisor's name.
  final SupervisorName name;

  /// The queue connection; `QUEUE_CONNECTION` when null.
  final String? connection;

  /// The queues, in priority order.
  final List<QueueName> queues;

  /// How workers are spread over [queues].
  final BalanceStrategy balance;

  /// What [BalanceStrategy.auto] sizes the pool by.
  final AutoScalingStrategy autoScalingStrategy;

  /// The fewest workers (0: none while every queue is empty).
  final int minProcesses;

  /// The most workers.
  final int maxProcesses;

  /// The most workers added or removed per evaluation.
  final int balanceMaxShift;

  /// How often the pool is evaluated.
  final Duration balanceCooldown;

  /// A worker is replaced after this long (`--max-time`; 0 is never).
  final Duration? maxTime;

  /// A worker is replaced after this many jobs (`--max-jobs`; 0 is never).
  final int? maxJobs;

  /// Overrides the jobs' `tries`.
  final int? tries;

  /// Overrides the jobs' backoff.
  final List<Duration>? backoff;

  /// Overrides the jobs' timeout.
  final Duration? timeout;

  /// The wait of an idle worker between polls.
  final Duration sleep;

  /// The workers take jobs in maintenance mode too (`dartisan down`), when
  /// those of the other supervisors wait (`--force`).
  final bool force;

  /// Horizon's `nice`: accepted for parity, with no effect on isolates.
  final int nice;

  /// The plan as a map (`config:show`).
  Map<String, Object?> toMap() => <String, Object?>{
    'name': name.value,
    'connection': connection,
    'queue': [for (final q in queues) q.value],
    'balance': balance.name,
    'autoScalingStrategy': autoScalingStrategy.name,
    'minProcesses': minProcesses,
    'maxProcesses': maxProcesses,
    'balanceMaxShift': balanceMaxShift,
    'balanceCooldown': balanceCooldown.inSeconds,
    'maxTime': maxTime?.inSeconds,
    'maxJobs': maxJobs,
    'tries': tries,
    'backoff': backoff == null ? null : [for (final b in backoff!) b.inSeconds],
    'timeout': timeout?.inSeconds,
    'sleep': sleep.inSeconds,
    'force': force,
    'nice': nice,
  };
}

/// How long Horizon keeps what it records (Horizon's `trim`).
final class HorizonTrim {
  /// Recent, pending and completed jobs for an hour; failed and monitored
  /// ones for a week.
  const HorizonTrim({
    this.recent = const Duration(minutes: 60),
    this.pending = const Duration(minutes: 60),
    this.completed = const Duration(minutes: 60),
    this.recentFailed = const Duration(days: 7),
    this.failed = const Duration(days: 7),
    this.monitored = const Duration(days: 7),
  });

  /// Recent jobs.
  final Duration recent;

  /// Pending jobs.
  final Duration pending;

  /// Completed jobs.
  final Duration completed;

  /// Recently failed jobs.
  final Duration recentFailed;

  /// Failed jobs.
  final Duration failed;

  /// Jobs of monitored tags.
  final Duration monitored;

  /// In minutes, as `config/horizon.php` writes them.
  Map<String, Object?> toMap() => <String, Object?>{
    'recent': recent.inMinutes,
    'pending': pending.inMinutes,
    'completed': completed.inMinutes,
    'recent_failed': recentFailed.inMinutes,
    'failed': failed.inMinutes,
    'monitored': monitored.inMinutes,
  };
}

/// The `HORIZON_*` settings and the supervisors (Laravel Horizon's
/// `config/horizon.php`): scalars from `.env`, plans in Dart.
final class HorizonConfig implements ConfigSection {
  /// Horizon's settings; usually [HorizonConfig.fromEnv].
  const HorizonConfig({
    this.enabled = true,
    this.name,
    this.path = '/horizon',
    this.store = 'process',
    this.storeConnection,
    this.storeMaxPerStatus = 10000,
    this.plans = const [SupervisorPlan(name: SupervisorName('supervisor-1'))],
    this.waits = const {'database:default': Duration(seconds: 60)},
    this.trim = const HorizonTrim(),
    this.silenced = const <String>[],
    this.silencedTags = const <String>[],
    this.fastTermination = false,
    this.memoryLimit = 0,
    this.killGrace = const Duration(seconds: 10),
    this.shutdownTimeout = const Duration(seconds: 30),
    this.heartbeat = const Duration(seconds: 1),
    this.ewmaAlpha = 0.3,
    this.jobsPerProcess = 100,
    this.quarantineAfter = 2,
    this.allowSqlite = false,
    this.idleTxTimeout,
  });

  /// The settings in `HORIZON_*`, with the supervisors of [defaults], each
  /// replaced by the one of the same name in `environments[APP_ENV]` and
  /// joined by the others there (Laravel's `defaults` and `environments`).
  factory HorizonConfig.fromEnv(
    Env env, {
    List<SupervisorPlan> defaults = const [
      SupervisorPlan(name: SupervisorName('supervisor-1')),
    ],
    Map<String, List<SupervisorPlan>> environments = const {},
    Map<String, Duration>? waits,
  }) => HorizonConfig(
    enabled: env.boolean('HORIZON_ENABLED', true),
    name: switch (env.maybeString('HORIZON_NAME')) {
      null || '' => null,
      final name => name,
    },
    path: switch (env.maybeString('HORIZON_PATH')?.trim().toLowerCase()) {
      null || '' || 'null' || '(null)' => '/horizon',
      _ => env.string('HORIZON_PATH'),
    },
    store: env.string('HORIZON_STORE', 'process'),
    storeConnection: switch (env.maybeString('HORIZON_STORE_CONNECTION')) {
      null || '' => null,
      final name => name,
    },
    storeMaxPerStatus: env.integer('HORIZON_STORE_MAX_PER_STATUS', 10000),
    plans: resolvePlans(
      defaults,
      environments[env.string('APP_ENV', 'production')] ?? const [],
    ),
    waits: waits ?? const {'database:default': Duration(seconds: 60)},
    fastTermination: env.boolean('HORIZON_FAST_TERMINATION', false),
    memoryLimit: env.integer('HORIZON_MEMORY_LIMIT', 0),
    killGrace: Duration(seconds: env.integer('HORIZON_KILL_GRACE', 10)),
    shutdownTimeout: Duration(
      seconds: env.integer('HORIZON_SHUTDOWN_TIMEOUT', 30),
    ),
    heartbeat: Duration(
      milliseconds: env.integer('HORIZON_HEARTBEAT_MS', 1000),
    ),
    ewmaAlpha: double.tryParse(env.string('HORIZON_EWMA_ALPHA', '0.3')) ?? 0.3,
    jobsPerProcess: env.integer('HORIZON_JOBS_PER_PROCESS', 100),
    quarantineAfter: env.integer('HORIZON_QUARANTINE_AFTER', 2),
    allowSqlite: env.boolean('HORIZON_ALLOW_SQLITE', false),
    idleTxTimeout: switch (env.maybeString('HORIZON_IDLE_TX_TIMEOUT')) {
      final String s when int.tryParse(s) != null => Duration(
        seconds: int.parse(s),
      ),
      _ => null,
    },
  );

  /// [defaults] with each plan of [overrides] put in place of the one of the
  /// same name, or added after them.
  static List<SupervisorPlan> resolvePlans(
    List<SupervisorPlan> defaults,
    List<SupervisorPlan> overrides,
  ) {
    final byName = {for (final plan in defaults) plan.name.value: plan};
    for (final plan in overrides) {
      byName[plan.name.value] = plan;
    }
    return List.unmodifiable(byName.values);
  }

  /// `false` runs no supervisor and answers 404 on the dashboard
  /// (`HORIZON_ENABLED`).
  final bool enabled;

  /// Shown in the dashboard and notifications (`HORIZON_NAME`).
  final String? name;

  /// The dashboard's path (`HORIZON_PATH`).
  final String path;

  /// Where Horizon keeps what it records (`HORIZON_STORE`): `process`
  /// (the coordinator, one process), `database` or `redis`.
  final String store;

  /// The connection of a `database` or `redis` store
  /// (`HORIZON_STORE_CONNECTION`).
  final String? storeConnection;

  /// The most jobs a `redis` store lists per status
  /// (`HORIZON_STORE_MAX_PER_STATUS`, 10 000): about 15 MB of Redis for
  /// the job lists at any rate, which at 1 000 jobs a second is about
  /// ten seconds of completed jobs. Counts, rates and snapshots are not
  /// limited by it.
  final int storeMaxPerStatus;

  /// The supervisors, resolved for `APP_ENV`.
  final List<SupervisorPlan> plans;

  /// `connection:queue` → the wait past which `LongWaitDetected` fires, and
  /// the target wait of [AutoScalingStrategy.time].
  final Map<String, Duration> waits;

  /// How long records are kept.
  final HorizonTrim trim;

  /// Job names not listed as completed.
  final List<String> silenced;

  /// Jobs with these tags are not listed as completed.
  final List<String> silencedTags;

  /// `horizon:terminate` returns before the workers finished
  /// (`HORIZON_FAST_TERMINATION`).
  final bool fastTermination;

  /// Workers are replaced one by one once the process's resident memory
  /// passes this many megabytes (`HORIZON_MEMORY_LIMIT`, 0 for none). Isolates
  /// share one heap, so this is the process's, not a worker's.
  final int memoryLimit;

  /// A job running this long past its timeout has its isolate killed
  /// (`HORIZON_KILL_GRACE`, seconds): its timeout is the one the processor
  /// enforces (the plan's `timeout`, otherwise the job's own), and the kill
  /// comes at the latest one heartbeat (at least a second) before
  /// `QUEUE_RETRY_AFTER`, after which another worker may take the job.
  final Duration killGrace;

  /// How long `dartisan horizon` waits, on SIGTERM, SIGINT or
  /// `horizon:terminate`, for its workers to finish their jobs
  /// (`HORIZON_SHUTDOWN_TIMEOUT`, whole seconds, 30 by default; 0 waits for
  /// none). A worker still running a job then is killed, and its job made
  /// available again at once, its attempt counted: with tries left it runs
  /// again, otherwise it fails with `MaxAttemptsExceededException`, as
  /// after a lease kill or a crash. Set it below the grace period of the
  /// process manager (Kubernetes `terminationGracePeriodSeconds`, systemd
  /// `TimeoutStopSec`), which kills the process past it.
  ///
  /// Laravel Horizon has no such setting: its master waits for the longest
  /// supervisor `timeout`. The workers of Horizon embedded in the server
  /// (`serve --embed-worker=horizon`) get three quarters of the server's
  /// `SHUTDOWN_TIMEOUT` instead; after a kill that left database locks
  /// (exit 75), the command waits [killGrace].
  final Duration shutdownTimeout;

  /// How often workers report to the supervisor (`HORIZON_HEARTBEAT_MS`).
  /// An idle worker silent for three heartbeats beyond the next is killed
  /// (its lease); one running a job is judged by the job's timeout
  /// instead (see [killGrace]), since a job doing synchronous work blocks
  /// its isolate and its heartbeats.
  final Duration heartbeat;

  /// How long before a job's reservation ends (when the queue may hand it
  /// to another worker) the master kills a worker blocked on it: a
  /// [heartbeat], at least a second.
  Duration get reclaimMargin => marginFor(heartbeat);

  /// [reclaimMargin] for a [heartbeat]: the heartbeat, at least a second.
  static Duration marginFor(Duration heartbeat) =>
      heartbeat > const Duration(seconds: 1)
      ? heartbeat
      : const Duration(seconds: 1);

  /// How long an idle worker may stay silent before the master kills it
  /// (reason `lease`): four heartbeats, and on a SQLite file queue at least
  /// its [sqliteBusyTimeout] plus two heartbeats. A worker waiting for the
  /// SQLite write lock waits inside one blocking call and sends nothing
  /// meanwhile; killed there, it would force a restart of the process
  /// ([sqliteWarning]) for a wait SQLite itself ends. The SQLite part is
  /// at most [maxSqliteLease]: a worker stuck longer than that is killed,
  /// not left unnoticed for as long as `busy_timeout` says.
  static Duration idleLease(Duration heartbeat, {Duration? sqliteBusyTimeout}) {
    final beats = heartbeat * 4;
    if (sqliteBusyTimeout == null) {
      return beats;
    }
    // Compared before adding: nothing past the cap is summed.
    final room = maxSqliteLease - heartbeat * 2;
    final sqlite = sqliteBusyTimeout >= room
        ? maxSqliteLease
        : sqliteBusyTimeout + heartbeat * 2;
    return sqlite > beats ? sqlite : beats;
  }

  /// The longest lease a SQLite `busy_timeout` gives an idle worker
  /// ([idleLease]); four heartbeats can still be longer.
  static const Duration maxSqliteLease = Duration(minutes: 10);

  /// The `busy_timeout` the SQLite file a supervisor of [config] works as
  /// its queue ([onSqliteFile]) really has on its connection, as the
  /// driver applies it (`SqliteDriver.appliedBusyTimeout`): the option,
  /// 5 s when unset, and zero where no `busy_timeout` is set (a `file:`
  /// URI) or one SQLite does not take. Null for any other queue: its lease
  /// is four heartbeats.
  static Duration? sqliteBusyTimeout(ConfigRepository config) {
    if (!onSqliteFile(config)) {
      return null;
    }
    final database = config.section<DatabaseConfig>();
    final name = database.defaultConnection;
    return SqliteDriver.fromConfig(
      name,
      database.connections[name]!,
    ).appliedBusyTimeout;
  }

  /// Whether a lease round of the master is deferred: it ran [late] (past
  /// its heartbeat) by more than [lateness], and fewer than three rounds
  /// in a row were deferred already ([deferred]). A late round may read
  /// heartbeats the master has not handled yet; deferring lets them in.
  /// The bound keeps a master that is always late killing a silent worker
  /// at most three lease rounds later (rounds of a late master are longer
  /// than a heartbeat, so that is more than three heartbeats).
  static bool deferLeaseRound({
    required Duration late,
    required int deferred,
    required Duration heartbeat,
  }) => late > lateness(heartbeat) && deferred < maxDeferredLeaseRounds;

  /// How late a lease round may run and still count as on time: half a
  /// [heartbeat], and at least [minimumLateness], above the jitter of an
  /// idle machine's timers.
  static Duration lateness(Duration heartbeat) {
    final half = heartbeat ~/ 2;
    return half > minimumLateness ? half : minimumLateness;
  }

  /// The least [lateness]: timers of an idle Windows machine fire up to
  /// about 15 ms late, which half of a small heartbeat does not cover.
  static const Duration minimumLateness = Duration(milliseconds: 50);

  /// The most lease rounds deferred in a row ([deferLeaseRound]).
  static const int maxDeferredLeaseRounds = 3;

  /// The sentence the SQLite warning ends with: how long an idle worker is
  /// given ([idleLease]) for the queue's [busyTimeout], and what is off
  /// when that `busy_timeout` is zero or past [maxSqliteLease].
  static String sqliteLeaseNote(Duration heartbeat, Duration busyTimeout) {
    final lease = idleLease(heartbeat, sqliteBusyTimeout: busyTimeout);
    final ms = busyTimeout.inMilliseconds;
    if (busyTimeout == Duration.zero) {
      return 'The queue connection has no busy_timeout (a file: URI, or a '
          'value SQLite does not take): a worker gets SQLITE_BUSY instead of '
          'waiting for the write lock. An idle worker is given four '
          'heartbeats, ${lease.inMilliseconds} ms, before it counts as gone.';
    }
    if (busyTimeout + heartbeat * 2 > maxSqliteLease) {
      return 'busy_timeout ($ms ms) is longer than the longest idle lease: '
          'an idle worker is given ${lease.inMilliseconds} ms before it '
          'counts as gone, and one still waiting for the write lock then is '
          'killed. Lower busy_timeout below '
          '${maxSqliteLease.inMinutes} minutes.';
    }
    return 'An idle worker is given busy_timeout ($ms ms) plus two '
        'heartbeats, ${lease.inMilliseconds} ms, before it counts as gone.';
  }

  /// The shortest time the queue named [connection] keeps a job reserved
  /// after its pop or an extension, for a [retryAfter]: a second less on
  /// the database queue, which counts whole seconds; [retryAfter] on Redis.
  /// Chosen by the connection's name, which is the built-in driver's:
  /// null for any other (a driver of your own is not judged here).
  static Duration? shortestReservation(
    String connection,
    Duration retryAfter,
  ) => switch (connection) {
    'database' => Duration(seconds: retryAfter.inSeconds - 1),
    'redis' => retryAfter,
    _ => null,
  };

  /// The smoothing of arrival rates and service times
  /// (`HORIZON_EWMA_ALPHA`, 0.3).
  final double ewmaAlpha;

  /// Waiting jobs per worker of [AutoScalingStrategy.size]
  /// (`HORIZON_JOBS_PER_PROCESS`, 100).
  final int jobsPerProcess;

  /// A job that brought its worker down this many times in a row is moved
  /// to `failed_jobs` (`HORIZON_QUARANTINE_AFTER`, 2). It is looked up
  /// among the first 1 000 waiting jobs of its queue, and between that look
  /// up and its removal another worker may still take it.
  final int quarantineAfter;

  /// Lets the embedded supervisor run on a SQLite file queue
  /// (`HORIZON_ALLOW_SQLITE`, development only): a worker killed while
  /// holding its connection keeps the database's write lock until the
  /// process restarts, and the HTTP server shares that process.
  final bool allowSqlite;

  /// `HORIZON_IDLE_TX_TIMEOUT` in seconds: `null` (unset) for the default
  /// of [workerIdleTransactionTimeout], [Duration.zero] for none.
  final Duration? idleTxTimeout;

  /// The `DB_IDLE_TRANSACTION_TIMEOUT` the workers' applications get when
  /// the environment sets none: the server then ends a session a killed
  /// worker left inside a transaction, should the supervisor fail to end
  /// it itself. By default the longest plan timeout (60 s for a plan
  /// without one) plus [killGrace] plus three heartbeats, in whole seconds;
  /// `null` with `HORIZON_IDLE_TX_TIMEOUT=0`.
  Duration? get workerIdleTransactionTimeout {
    final set = idleTxTimeout;
    if (set != null) {
      return set > Duration.zero ? set : null;
    }
    var longest = Duration.zero;
    for (final plan in plans) {
      final timeout = plan.timeout ?? const Duration(seconds: 60);
      if (timeout > longest) {
        longest = timeout;
      }
    }
    final total = longest + killGrace + heartbeat * 3;
    return Duration(seconds: (total.inMilliseconds / 1000).ceil());
  }

  /// The warning given wherever Horizon runs on a SQLite file queue.
  static const String sqliteWarning =
      'SQLite: a killed Horizon worker holds its write lock until this '
      'process restarts. Horizon then stops and exits with 75 for the '
      'process manager to restart it. Use PostgreSQL, MySQL or '
      'QUEUE_CONNECTION=redis in production.';

  /// Whether a supervisor of [config] works the `database` queue on a
  /// SQLite file (the database queue uses the default database
  /// connection; `:memory:` is refused with several isolates anyway).
  static bool onSqliteFile(ConfigRepository config) {
    final horizon = config.section<HorizonConfig>();
    final queue = config.section<QueueConfig>().defaultConnection;
    final database = config.section<DatabaseConfig>();
    final connection = database.connections[database.defaultConnection];
    final sqliteFile =
        connection?.driver == 'sqlite' && connection?.database != ':memory:';
    return sqliteFile &&
        horizon.plans.any((p) => (p.connection ?? queue) == 'database');
  }

  /// The target wait of [queue] on [connection]: its [waits] entry, or 60 s.
  Duration waitFor(String connection, String queue) =>
      waits['$connection:$queue'] ?? const Duration(seconds: 60);

  @override
  String get key => 'horizon';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'enabled': enabled,
    'name': name,
    'path': path,
    'store': store,
    'store_connection': storeConnection,
    'store_max_per_status': storeMaxPerStatus,
    'defaults': [for (final plan in plans) plan.toMap()],
    'waits': {
      for (final MapEntry(:key, :value) in waits.entries) key: value.inSeconds,
    },
    'trim': trim.toMap(),
    'silenced': silenced,
    'silenced_tags': silencedTags,
    'fast_termination': fastTermination,
    'memory_limit': memoryLimit,
    'kill_grace': killGrace.inSeconds,
    'shutdown_timeout': shutdownTimeout.inSeconds,
    'heartbeat_ms': heartbeat.inMilliseconds,
    'ewma_alpha': ewmaAlpha,
    'jobs_per_process': jobsPerProcess,
    'quarantine_after': quarantineAfter,
    'allow_sqlite': allowSqlite,
    'idle_tx_timeout': workerIdleTransactionTimeout?.inSeconds ?? 0,
  };

  /// Why `HORIZON_STORE=process` shows nothing in a dashboard served by
  /// another process than the one running Horizon.
  static const String storeProcessWarning =
      'HORIZON_STORE=process keeps what Horizon records in the coordinator '
      'of the process running it: when Horizon runs in a process of its own '
      '(`dartisan horizon`), a dashboard served by another process (`serve`) '
      'shows no jobs or metrics. Use HORIZON_STORE=database (with the '
      'CreateHorizonTables migration) or redis, serve the dashboard from '
      'that process (`dartisan horizon --dashboard=:8090`), or embed Horizon '
      'in the server (`serve --embed-worker=horizon`).';

  /// Problems `ConfigValidator` reports: bounds of each plan, plan names
  /// used twice, [waits] for queues no plan works, and the store.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final horizon = config.section<HorizonConfig>();
    final issues = <ConfigIssue>[];
    final names = <String>{};
    final worked = <String>{};
    final defaultConnection = config.section<QueueConfig>().defaultConnection;
    for (final plan in horizon.plans) {
      if (!names.add(plan.name.value)) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}] is defined twice.',
          ),
        );
      }
      if (plan.minProcesses < 0) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}]: minProcesses must be 0 '
            'or more.',
          ),
        );
      }
      final floor = plan.minProcesses < 1 ? 1 : plan.minProcesses;
      if (plan.maxProcesses < floor) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}]: maxProcesses '
            '(${plan.maxProcesses}) must be at least $floor.',
          ),
        );
      }
      if (plan.balanceMaxShift < 1) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}]: balanceMaxShift must '
            'be at least 1.',
          ),
        );
      }
      if (plan.balance == BalanceStrategy.auto &&
          plan.balanceCooldown < const Duration(milliseconds: 1)) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}]: balanceCooldown must '
            'be at least 1 ms: it is the pause between two rounds of '
            'balancing.',
          ),
        );
      }
      if (plan.queues.isEmpty) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'Horizon supervisor [${plan.name.value}] has no queues.',
          ),
        );
      }
      for (final queue in plan.queues) {
        worked.add('${plan.connection ?? defaultConnection}:${queue.value}');
      }
      final retryAfter = config.section<QueueConfig>().retryAfter;
      if (plan.timeout case final timeout?
          when timeout + horizon.killGrace > retryAfter) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.warning,
            'Horizon supervisor [${plan.name.value}]: timeout '
            '(${timeout.inSeconds}s) plus killGrace '
            '(${horizon.killGrace.inSeconds}s) exceeds QUEUE_RETRY_AFTER '
            '(${retryAfter.inSeconds}s): a worker whose job blocks its '
            'isolate is killed at retry_after, before its timeout, since '
            'another worker may take the job from then on. Set '
            'QUEUE_RETRY_AFTER above both.',
          ),
        );
      }
    }
    for (final queue in horizon.waits.keys) {
      if (!worked.contains(queue)) {
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.warning,
            'Horizon waits names [$queue], which no supervisor works.',
          ),
        );
      }
    }
    if (!const {'process', 'database', 'redis'}.contains(horizon.store)) {
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_STORE=${horizon.store} is not a Horizon store (process, '
          'database, redis).',
        ),
      );
    }
    if (horizon.storeMaxPerStatus < 1) {
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_STORE_MAX_PER_STATUS=${horizon.storeMaxPerStatus}: the '
          'redis store lists at least one job per status.',
        ),
      );
    }
    if (horizon.killGrace.isNegative) {
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_KILL_GRACE=${horizon.killGrace.inSeconds}: below 0 a job '
          'is killed before its timeout (10 by default).',
        ),
      );
    }
    if (horizon.shutdownTimeout.isNegative) {
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_SHUTDOWN_TIMEOUT=${horizon.shutdownTimeout.inSeconds}: '
          'the seconds Horizon waits for its workers to stop must be 0 or '
          'more (30 by default).',
        ),
      );
    }
    if (horizon.ewmaAlpha <= 0 || horizon.ewmaAlpha > 1) {
      issues.add(
        const ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_EWMA_ALPHA must be above 0 and at most 1.',
        ),
      );
    }
    final embedded = env
        .list('SERVER_EMBED_WORKERS', const <String>[])
        .any((name) => name.trim() == 'horizon');
    if (embedded && embedRefused(config)) {
      issues.add(ConfigIssue(ConfigIssueLevel.error, embedSqliteMessage));
    }
    // HORIZON_STORE=process is wrong only for a `dartisan horizon` serving
    // no dashboard of its own, which configuration cannot tell:
    // [storeProcessWarning] is printed by that command when it starts so.
    if (horizon.heartbeat < leastHeartbeat) {
      // In every environment: below it the master kills healthy workers
      // and logs every round whatever the machine (0 ms: hundreds of lines
      // a second). Tests that need a shorter one build HorizonConfig
      // directly.
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.error,
          'HORIZON_HEARTBEAT_MS=${horizon.heartbeat.inMilliseconds} is below '
          '${leastHeartbeat.inMilliseconds} ms: idle workers would be killed '
          'and every lease round logged as late. Use '
          '${minimumHeartbeat.inMilliseconds} ms or more (1000 by default).',
        ),
      );
    } else if (horizon.heartbeat < minimumHeartbeat &&
        env.string('APP_ENV', 'production') != 'testing') {
      issues.add(
        ConfigIssue(
          ConfigIssueLevel.warning,
          'HORIZON_HEARTBEAT_MS=${horizon.heartbeat.inMilliseconds}: an idle '
          'worker silent for four heartbeats is killed, so on a busy host '
          'healthy workers are killed at this rate. Use '
          '${minimumHeartbeat.inMilliseconds} ms or more (1000 by default).',
        ),
      );
    }
    issues.addAll(retryAfterIssues(config));
    return issues;
  }

  /// `QUEUE_RETRY_AFTER` too short for Horizon: the master kills a worker
  /// blocked on a job [reclaimMargin] before the queue may hand the job to
  /// another worker, and less than a second would be left to run it. The
  /// database queue counts whole seconds, so a job may be handed out again
  /// up to a second before `retry_after`. Only the built-in database and
  /// Redis queues are checked ([shortestReservation] goes by the
  /// connection's name); a queue driver of your own is not.
  static List<ConfigIssue> retryAfterIssues(ConfigRepository config) {
    final horizon = config.section<HorizonConfig>();
    final queue = config.section<QueueConfig>();
    final margin = horizon.reclaimMargin;
    final issues = <ConfigIssue>[];
    final connections = {
      for (final plan in horizon.plans)
        plan.connection ?? queue.defaultConnection,
    };
    for (final connection in connections) {
      final reserved = shortestReservation(connection, queue.retryAfter);
      if (reserved == null) {
        continue;
      }
      final note = connection == 'database'
          ? ' (the database queue counts whole seconds: it may hand a job '
                'out a second early)'
          : '';
      final left = reserved - margin;
      if (left < const Duration(seconds: 1)) {
        final least = Duration(
          milliseconds:
              margin.inMilliseconds +
              1000 +
              (connection == 'database' ? 1000 : 0),
        );
        issues.add(
          ConfigIssue(
            ConfigIssueLevel.error,
            'QUEUE_RETRY_AFTER=${queue.retryAfter.inSeconds} leaves Horizon '
            '${left.isNegative ? 0 : left.inMilliseconds} ms to run a job on '
            'the $connection queue before it kills the worker, '
            '${margin.inMilliseconds} ms before the queue may hand the job '
            'to another$note. Set it to at least '
            '${(least.inMilliseconds / 1000).ceil()}.',
          ),
        );
      }
    }
    return issues;
  }

  /// Below this heartbeat [check] warns outside `APP_ENV=testing`: four
  /// heartbeats are the lease of an idle worker, and a busy host delays
  /// heartbeats by a few hundred milliseconds.
  static const Duration minimumHeartbeat = Duration(milliseconds: 250);

  /// Below this heartbeat [check] refuses the configuration, in every
  /// environment ([minimumHeartbeat] only warns): it is [minimumLateness],
  /// so a lease round on time is never mistaken for a late one.
  static const Duration leastHeartbeat = minimumLateness;

  /// Why the embedded supervisor refuses a SQLite file queue.
  static const String embedSqliteMessage =
      'Horizon embedded in the server (serve --embed-worker=horizon) works '
      'the database queue on a SQLite file: a worker killed while holding '
      'its connection would hold the write lock of the database the HTTP '
      'server uses until the process restarts. Use PostgreSQL or MySQL, '
      'QUEUE_CONNECTION=redis, or serve --embed-queue (one worker, never '
      'killed); HORIZON_ALLOW_SQLITE=1 allows it for development.';

  /// Whether the embedded supervisor must refuse to start: a SQLite file
  /// queue, workers to run, and no `HORIZON_ALLOW_SQLITE`.
  static bool embedRefused(ConfigRepository config) {
    final horizon = config.section<HorizonConfig>();
    return onSqliteFile(config) &&
        !horizon.allowSqlite &&
        horizon.plans.fold(0, (sum, p) => sum + p.maxProcesses) > 0;
  }
}
