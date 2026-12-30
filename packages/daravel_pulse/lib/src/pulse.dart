import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';

import 'config.dart';
import 'failed_jobs.dart';
import 'recorder.dart';
import 'storage.dart';
import 'ui.dart';
import 'worker_share.dart';

/// `withPulse()` on the application builder.
extension PulseApplicationBuilder on ApplicationBuilder {
  /// Records requests, slow queries, exceptions and jobs, and serves the
  /// dashboard at [path] (`PULSE_PATH`, `/pulse`).
  ///
  /// Who may open it is decided as Laravel Pulse does: `APP_ENV=local`
  /// passes; otherwise [Pulse.auth] when set, else the `viewPulse` gate;
  /// anything else is a 403 (`APP_ENV=testing` too). [middleware] only
  /// runs before that decision: without it, the `web` group when the
  /// application registers it (the session and its user), else none.
  /// Middleware the application does not register is a ConfigException.
  ///
  /// With `PULSE_STORAGE_DRIVER=database` the data goes to the tables of
  /// [CreatePulseTables] (list it in the migrations): every isolate of
  /// every server writes what it recorded every `PULSE_PUBLISH_SECONDS`,
  /// and once more when the application stops, for at most five seconds.
  /// A [PulseStorage] the application binds (`withBindings`) is used in
  /// place of the database one.
  ApplicationBuilder withPulse({String? path, List<Object>? middleware}) =>
      withConfig<PulseConfig>(PulseConfig.fromEnv)
          .withProviders([_PulseProvider(path, middleware)])
          .withShutdown((container) async {
            final storage = container.resolved<PulseStorage>();
            final recorder = container.resolved<PulseRecorder>();
            if (recorder == null) {
              return;
            }
            // This write is the last: no timer write, no dashboard write
            // from now on, since the connections are closing. A timer left
            // would keep the isolate of a worker running.
            Pulse._writer(recorder).close(within: Pulse._shutdownWrite);
            if (storage != null) {
              await Pulse._write(
                container,
                recorder,
                storage,
                last: true,
              ).timeout(
                Pulse._shutdownWrite,
                onTimeout: () => container.tryMake<Logger>()?.warning(
                  'Pulse stopped waiting for its storage after '
                  '${Pulse._shutdownWrite.inSeconds} seconds: what this '
                  'isolate recorded since its last write is lost.',
                ),
              );
            }
          });
}

final class _PulseProvider extends ServiceProvider {
  _PulseProvider(this.path, this.given);
  final String? path;
  final List<Object>? given;

  @override
  void boot(Container container) {
    final config = container.make<ConfigRepository>().section<PulseConfig>();
    final base = _trim(path ?? config.path);
    final own = container.bound<PulseStorage>();
    final database = config.enabled && (config.storage == 'database' || own);
    // In a shared store, each isolate is named after its server too.
    final recorder = PulseRecorder(
      worker: database
          ? '${Platform.localHostname}/'
                '${Isolate.current.debugName ?? Isolate.current.hashCode}'
          : null,
    );
    container.instance<PulseRecorder>(recorder);
    if (database && !own) {
      final db = container.make<DatabaseManager>();
      // ignore: invalid_use_of_internal_member (the framework's own)
      final connection = ConnectionTables.connectionOf(
        db,
        container.make<ConfigRepository>(),
        config.storageConnection,
      );
      // Not where another database stands in for the one of the setting.
      if (connection == config.storageConnection &&
          _onSqlite(db, connection) &&
          !config.storageAllowSqlite) {
        throw ConfigException(
          'PULSE_STORAGE_DRIVER=database needs a database server '
          '(PostgreSQL, MySQL or MariaDB) on '
          '${config.storageConnection ?? 'the default connection'}: SQLite '
          'blocks the isolate while it waits for its write lock, and every '
          'server shares one store only through a server. Set '
          'PULSE_STORAGE_ALLOW_SQLITE=true to use SQLite anyway (one '
          'server, tests).',
        );
      }
      container.instance<PulseStorage>(
        DatabasePulseStorage(db, connection: connection),
      );
    }
    if (config.enabled) {
      Pulse._record(container, recorder, config, base);
    }
    final middleware = DashboardGate.middleware(
      container.make<MiddlewareRegistry>(),
      given,
      setup: 'withPulse',
      authHint: 'Pulse.auth',
    );
    Pulse.routes(container.make<Router>(), path: base, middleware: middleware);
  }

  /// False for a driver under a name of the application's own
  /// (`withDatabaseDriver`): what it is shows only once it is connected.
  static bool _onSqlite(DatabaseManager db, String? connection) {
    try {
      return db.dialectOf(connection) == .sqlite;
    } on UnsupportedError {
      return false;
    }
  }

  static String _trim(String path) => path.length > 1 && path.endsWith('/')
      ? path.substring(0, path.length - 1)
      : path;
}

/// The dashboard's routes and the hooks that feed it.
abstract final class Pulse {
  /// The topic of the isolates' reports on the coordinator: what each says
  /// of itself. The topics of the ten minutes it recorded in start with it.
  static const String topic = 'pulse';

  static FutureOr<bool> Function(Request request)? _authUsing;

  /// Who may see the dashboard outside `APP_ENV=local`, before the
  /// `viewPulse` gate; null forgets it. A Daravel addition (Laravel Pulse
  /// has only the gate), for applications without sessions. Kept per
  /// isolate: call it inside `createApp`, so that every worker isolate has
  /// it; an isolate without it asks the gate.
  static void auth(FutureOr<bool> Function(Request request)? callback) =>
      _authUsing = callback;

  static void _record(
    Container container,
    PulseRecorder recorder,
    PulseConfig config,
    String base,
  ) {
    container.make<MiddlewareRegistry>().prepend(
      PulseMiddleware(recorder, config, except: base),
    );
    container.make<ExceptionHandler>().report<Object>((error, stack, _) {
      final client =
          (error is HttpException && error.status < 500) ||
          // An answer whatever its status, which Laravel does not report.
          error is AuthorizationException ||
          error is ValidationException;
      if (!client) {
        recorder.recordException(error, stack);
      }
    });
    final work = _WorkTallies(recorder, config);
    container.make<DatabaseManager>().listen((QueryExecuted query) {
      if (DatabasePulseStorage.writing) {
        // Pulse's own storage: not the application's queries.
        return;
      }
      if (query.time >= config.slowQueryThreshold) {
        recorder.recordQuery(query.sql, query.connectionName, query.time);
      }
      if (query.poolWait >= config.poolWaitThreshold) {
        recorder.recordPoolWait(query.connectionName, query.poolWait);
      }
      final unit = work.current;
      final tally = QueryTally.current;
      unit?.add(query.sql, query.time);
      // One that the application started counts whatever runs inside it.
      if (tally != null && (unit == null || !tally._ofRequest)) {
        tally.add(query.sql, query.time);
      }
    });
    container.make<DatabaseManager>().listenTransactions((event) {
      if (DatabasePulseStorage.writing) {
        // Pulse's own write: its wait is not the application's.
        return;
      }
      if (event is DbTransactionBeginning &&
          event.depth == 1 &&
          event.poolWait >= config.poolWaitThreshold) {
        recorder.recordPoolWait(event.connectionName, event.poolWait);
      }
    });
    container.make<EventDispatcher>()
      ..listen<JobProcessed>((JobProcessed job) {
        if (job.duration >= config.slowJobThreshold) {
          recorder.recordJob(job.jobName, job.queue, job.duration);
        }
      })
      ..listen<ShadowParityDrift>(recorder.recordParityDrift)
      // Each attempt, whatever it threw: there is no client whom a 4xx tells.
      // (Laravel's worker reports to the handler, which leaves those out.)
      ..listen<JobExceptionOccurred>(
        (JobExceptionOccurred job) => recorder.recordException(
          job.error,
          job.stackTrace ?? StackTrace.empty,
        ),
      )
      ..listen<JobFailed>(
        (JobFailed job) => recorder.recordJob(
          job.jobName,
          job.queue,
          Duration.zero,
          failed: true,
        ),
      );
    final channel = container.make<CoordinatorChannel>();
    if (container.tryMake<PulseStorage>() case final storage?) {
      // Each isolate writes what it recorded a few seconds after recording
      // something; one timer at a time, none when idle. The timer is not
      // the request's: it outlives it.
      final writer = _writer(recorder)
        ..publishEvery = config.publishEvery
        ..arm = () {
          _write(container, recorder, storage).ignore();
        };
      recorder.onRecord = writer.schedule;
    } else if (channel.isRemote) {
      // Under a supervisor each worker sends what it recorded a few seconds
      // after recording something; one timer at a time, none when idle.
      // None at the stop: the supervisor forgets a worker that ended.
      final writer = _writer(recorder)
        ..publishEvery = config.publishEvery
        ..arm = () {
          _share(recorder, channel).ignore();
        };
      recorder.onRecord = writer.schedule;
    }
  }

  /// How long the application's stop waits for the last write.
  static const Duration _shutdownWrite = Duration(seconds: 5);

  /// How far the clocks of two servers may be apart for the dashboard.
  static const Duration _skew = Duration(minutes: 1);

  static final Expando<_Writer> _writers = Expando<_Writer>('pulse writes');

  static _Writer _writer(PulseRecorder recorder) =>
      _writers[recorder] ??= _Writer();

  /// How long the dashboard waits for this isolate's write before it
  /// reads without it.
  static const Duration _dashboardWrite = Duration(seconds: 2);

  /// How long the dashboard waits for the storage's read before it shows
  /// this isolate alone (a pool of one connection, held by a write).
  static const Duration _dashboardRead = Duration(seconds: 5);

  /// Writes what [recorder] recorded since its last write to [storage],
  /// one write of a recorder at a time: a write asked for while one runs
  /// waits for it, and those asked for meanwhile are one. What a write
  /// could not store is given back, and the publish timer set for it.
  ///
  /// The write runs in the root zone, whoever asks for it: not inside a
  /// transaction of the request that asked (the dashboard's, say), where
  /// the storage would leave it out.
  static Future<void> _write(
    Container container,
    PulseRecorder recorder,
    PulseStorage storage, {
    bool last = false,
  }) {
    final writer = _writer(recorder);
    if (writer.closed && !last) {
      // The application stopped: its connections are closed.
      return Future<void>.value();
    }
    return writer.run(
      () => Zone.root.run(() async {
        final changes = recorder.takeChanges();
        try {
          if (!await storage.store(changes)) {
            recorder.giveBack(changes);
            writer.schedule();
          }
          writer.failing = false;
        } on Object catch (error) {
          recorder.giveBack(changes);
          writer.schedule();
          // Once until a write succeeds again, not every few seconds.
          if (!writer.failing) {
            writer.failing = true;
            container.tryMake<Logger>()?.warning(_failure(error, container));
          }
        }
      }),
    );
  }

  static String _failure(Object error, Container container) =>
      container.tryMake<DatabaseManager>()
          // ignore: invalid_use_of_internal_member (the framework's own)
          ?.missingTable(error, CreatePulseTables.tables) ==
          null
      ? 'Pulse could not write to its storage: $error'
      : "Pulse's tables are missing: list CreatePulseTables in the "
            'migrations and run them (dartisan migrate). $error';

  /// Registers the page and its API under [path], each request authorized
  /// after [middleware] (see `withPulse`).
  static void routes(
    Router router, {
    String path = '/pulse',
    List<Object> middleware = const [],
  }) {
    final prefix = path == '/' ? '' : path;
    router.group((r) {
      r
          .get(
            path,
            (Request request) => _guard(
              request,
              () => DashboardGate.htmxFullPageLoad(request) ?? _page(prefix),
            ),
          )
          .name('pulse');
      r.get(
        '$prefix/api/stats',
        (Request request) => _guard(request, () => _stats(request)),
      );
    }, middleware: middleware);
  }

  static PulseConfig get _config {
    final repository = Container.current.make<ConfigRepository>();
    return repository.hasSection<PulseConfig>()
        ? repository.section<PulseConfig>()
        : const PulseConfig();
  }

  static Future<Response> _guard(
    Request request,
    FutureOr<Response> Function() handler,
  ) async {
    if (!_config.enabled) {
      throw NotFoundHttpException();
    }
    if (!await DashboardGate.allows(
      request,
      ability: 'viewPulse',
      name: 'Pulse dashboard',
      callback: _authUsing,
    )) {
      throw const ForbiddenHttpException(
        'Pulse is closed outside local: with sessions, sign in as a user '
        'the viewPulse gate allows; without, Pulse.auth decides.',
      );
    }
    return handler();
  }

  static final math.Random _random = math.Random.secure();

  static Response _page(String base) {
    final nonce = base64Url
        .encode(List<int>.generate(18, (_) => _random.nextInt(256)))
        .replaceAll('=', '');
    return Response.html(
      pulsePage(base: base, nonce: nonce),
      headers: {
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'referrer-policy': 'no-referrer',
        'x-frame-options': 'DENY',
        'content-security-policy':
            "default-src 'none'; script-src 'nonce-$nonce'; "
            "style-src 'nonce-$nonce'; connect-src 'self'; img-src data:; "
            "frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      },
    );
  }

  static Future<Response> _stats(Request request) async {
    final container = Container.current;
    final window =
        PulseSnapshot.windows[request.query['period']] ??
        PulseSnapshot.windows['1h']!;
    final now = Clock.now();
    final all = await reports(container, window: window);
    var end = now;
    if (container.tryMake<PulseStorage>() != null) {
      // A server whose clock is a little ahead wrote minutes that are
      // still ahead of this one's: they count.
      for (final report in all) {
        final at = report['reported_at'] as int?;
        if (at != null &&
            at > end.millisecondsSinceEpoch &&
            at <= now.add(_skew).millisecondsSinceEpoch) {
          end = DateTime.fromMillisecondsSinceEpoch(at, isUtc: true);
        }
      }
    }
    // From a shared store: the workers and memory of the servers that are
    // running, not of every one that wrote in the window.
    final snapshot = PulseSnapshot.build(
      all,
      window: window,
      now: end,
      liveSince: container.tryMake<PulseStorage>() == null
          ? null
          : now
                .subtract(
                  _config.publishEvery * 3 > const Duration(minutes: 2)
                      ? _config.publishEvery * 3
                      : const Duration(minutes: 2),
                )
                .subtract(_skew),
    );
    snapshot['queues'] = await _queues(container);
    // daravel_horizon's dashboard, when the application has one: the
    // Queues card links to it (no dependency on the package).
    snapshot['horizon_path'] = horizonPath(container.make<Router>());
    snapshot['failed_jobs'] = await _failedJobs(container, now, window);
    snapshot['reverb'] = await reverb(container);
    // daravel_reverb's dashboard, when the application has one: the Reverb
    // card links to it (no dependency on the package).
    snapshot['reverb_path'] = reverbPath(container.make<Router>());
    snapshot['thresholds'] = {
      'requests_ms': _config.slowRequestThreshold.inMilliseconds,
      'queries_ms': _config.slowQueryThreshold.inMilliseconds,
      'jobs_ms': _config.slowJobThreshold.inMilliseconds,
      'pool_ms': _config.poolWaitThreshold.inMilliseconds,
      'parity_drifts': _config.parityDriftThreshold,
    };
    return Response.json(snapshot, headers: {'cache-control': 'no-store'});
  }

  /// Sends what [recorder] recorded to the coordinator, and sets the timer
  /// for what did not arrive.
  static Future<void> _share(
    PulseRecorder recorder,
    CoordinatorChannel channel,
  ) async {
    if (!await PulseWorkerShare(channel, topic).publish(recorder)) {
      _writer(recorder).schedule();
    }
  }

  /// The reports of every isolate: this one's, fresh, and under a
  /// supervisor what the others sent to the coordinator of the [window]
  /// (a day when null). With a [PulseStorage], those of every server that
  /// wrote in the [window], this isolate's written first.
  static Future<List<Map<String, Object?>>> reports(
    Container container, {
    Duration? window,
  }) async {
    final recorder = container.make<PulseRecorder>();
    if (container.tryMake<PulseStorage>() case final storage?) {
      // A write that hangs does not hold the dashboard: it reads what is
      // stored.
      await _write(
        container,
        recorder,
        storage,
      ).timeout(_dashboardWrite, onTimeout: () {});
      return _guarded(
        container,
        () => storage,
        (store) => store.reports(
          from: Clock.now()
              .subtract(window ?? PulseRecorder.retention)
              .subtract(_skew),
        ),
        (error) {
          // The dashboard still answers, with this isolate alone.
          container.tryMake<Logger>()?.warning(
            _failure(error, container).replaceFirst('write to', 'read'),
          );
          return [recorder.report()];
        },
      );
    }
    final own = recorder.report();
    final channel = container.make<CoordinatorChannel>();
    if (channel.isRemote) {
      await _share(recorder, channel);
    } else if (channel is! LocalCoordinatorChannel) {
      return [own];
    }
    // With one isolate the coordinator is in it: the embedded workers, in
    // isolates of their own, send it theirs.
    final all = await PulseWorkerShare(
      channel,
      topic,
    ).collect(window ?? PulseRecorder.retention);
    return [own, ...(all..remove(recorder.worker)).values];
  }

  /// The path of `daravel_horizon`'s dashboard (its `horizon.index` route),
  /// or null when the application has none.
  static String? horizonPath(Router router) {
    for (final route in router.routes) {
      if (route.routeName == 'horizon.index') {
        return route.path;
      }
    }
    return null;
  }

  /// The path of `daravel_reverb`'s dashboard (its `reverb.index` route),
  /// or null when the application has none.
  static String? reverbPath(Router router) {
    for (final route in router.routes) {
      if (route.routeName == 'reverb.index') {
        return route.path;
      }
    }
    return null;
  }

  /// The *Reverb* card: each isolate's last report of its Pusher activity
  /// (`ReverbStats`, every `REVERB_PULSE_INGEST_INTERVAL` while it has
  /// connections), one row per isolate and application. Empty, and the
  /// card hidden, when no isolate serves Pusher clients.
  static Future<List<Map<String, Object?>>> reverb(Container container) async {
    final Map<String, Object?> all;
    try {
      all = await ReverbStats.collect(container.make<CoordinatorChannel>());
    } on Object {
      return const [];
    }
    return [
      for (final MapEntry(key: worker, value: report) in all.entries)
        if (report case {'apps': final Map<Object?, Object?> apps})
          for (final MapEntry(key: app, value: stats) in apps.entries)
            if (stats case final Map<Object?, Object?> stats)
              {
                'worker': worker,
                'app': '$app',
                for (final MapEntry(:key, :value) in stats.entries)
                  '$key': value,
                'reported_at': report['at'],
              },
    ];
  }

  static Future<List<Map<String, Object?>>> _queues(Container container) async {
    final queue = container.make<QueueManager>();
    final connection = queue.config.defaultConnection;
    return [
      for (final name in _config.queues)
        {
          'connection': connection,
          'queue': name,
          'size': await _size(container, queue, connection, name),
        },
    ];
  }

  static Future<int?> _size(
    Container container,
    QueueManager queue,
    String connection,
    String name,
  ) => _guarded<QueueDriver, int?>(
    container,
    () => queue.connection(connection),
    (driver) => driver.size(name),
    // A missing jobs table or an unreachable Redis: shown as unknown.
    (_) => null,
  );

  /// `failed_jobs` rows of the window, newest first: they come from every
  /// worker process, not only from this server's isolates.
  static Future<Map<String, Object?>> _failedJobs(
    Container container,
    DateTime now,
    Duration window,
  ) => _guarded(
    container,
    () => container.make<QueueManager>().processor.failedJobs,
    (store) => FailedJobsCard.read(store, from: now.subtract(window)),
    (_) => {'count': null, 'more': false, 'recent': const <Object?>[]},
  );

  /// The transactions this read could join. A connection name belongs to
  /// its manager, which can differ from the application's even when both
  /// connections have the same name.
  static List<(DatabaseManager, String)> _transactionsFor(Object source) {
    switch (source) {
      case DatabasePulseStorage(:final db, :final connection) ||
          DatabaseQueue(:final db, :final connection) ||
          DatabaseFailedJobProvider(:final db, :final connection):
        return [
          if (db.inTransactionOn(connection))
            (db, connection ?? db.config.defaultConnection),
        ];
      case NonDatabaseQueueDriver() || MemoryFailedJobProvider():
        return const [];
      default:
        // An application wrapper could use any connection of any manager.
        // ignore: invalid_use_of_internal_member (the framework's own)
        return DatabaseManager.openTransactions;
    }
  }

  /// Resolve once so the driver we inspect is the one we read. A read
  /// that joins a transaction must finish its savepoint before returning,
  /// even past the dashboard deadline. Otherwise its queries can outlive
  /// the transaction. A failed read can use [fallback] only if the
  /// transaction survived.
  static Future<T> _guarded<S extends Object, T>(
    Container container,
    S Function() resolve,
    Future<T> Function(S source) read,
    T Function(Object error) fallback,
  ) async {
    final S source;
    try {
      source = resolve();
    } on Object catch (error) {
      return fallback(error);
    }
    final transactions = _transactionsFor(source);
    if (transactions.isEmpty) {
      try {
        return await read(source).timeout(_dashboardRead);
      } on Object catch (error) {
        return fallback(error);
      }
    }
    try {
      // A savepoint on each.
      var guarded = () => read(source);
      for (final (db, name) in transactions) {
        final inner = guarded;
        guarded = () => db.transaction(inner, connection: name);
      }
      return await guarded();
    } on Object catch (error, stack) {
      // Includes a SAVEPOINT refused by an already aborted PostgreSQL
      // transaction and a lost savepoint after a MySQL deadlock. No probe
      // query reaches the application's listeners.
      final ended = [
        for (final (db, name) in transactions)
          if (!db.transactionUsableOn(name)) name,
      ];
      if (ended.isNotEmpty) {
        Error.throwWithStackTrace(
          PulseTransactionEndedException(ended, error),
          stack,
        );
      }
      return fallback(error);
    }
  }
}

/// Times every request except the dashboard's own, and lists the slow
/// ones under their route pattern (`/users/{id}`, never the raw path).
/// The queries of one request, or of another unit of work (a job, a scheduled
/// task, a scope the application names), by statement. The bindings are already
/// out of the SQL, so `WHERE id = $1` is the same statement for every id; a
/// list of placeholders collapses, or each length of an `IN` would count apart.
final class QueryTally {
  static final Object _key = Object();
  static final RegExp _placeholder = RegExp(r'\$\d+');
  static final RegExp _list = RegExp(r'\(\s*\?(\s*,\s*\?)+\s*\)');
  static final RegExp _space = RegExp(r'\s+');

  /// The tally of the running request, if Pulse watches it, or the one that
  /// the application started inside it or elsewhere ([run]).
  static QueryTally? get current => Zone.current[_key] as QueryTally?;

  /// That of the running request, also inside one of the application.
  static QueryTally? get _request {
    for (Zone? zone = Zone.current; zone != null; zone = zone.parent) {
      if (zone[_key] case final QueryTally tally when tally._ofRequest) {
        return tally;
      }
    }
    return null;
  }

  /// Whether [PulseMiddleware] made it.
  bool _ofRequest = false;

  /// The most statements counted apart: past it, a new one only counts in
  /// [total]. An application that writes values into its SQL makes a new text
  /// each time.
  static const int _maxStatements = 512;

  final Map<String, int> _counts = {};

  /// Whether the unit ended: what its work still runs counts for nobody.
  bool _closed = false;

  /// When the unit has lasted too long to be one, if there is such a time.
  DateTime? _until;

  /// The unit around one with an [_until].
  QueryTally? _around;

  /// [_around], from [_until] to the end of this unit: all of its queries
  /// count there.
  QueryTally? _heir;

  /// The tally in which the queries of this unit count now; null when they
  /// count for nobody.
  QueryTally? get _counting {
    if (_until case final until? when !_closed && Clock.now().isAfter(until)) {
      _closed = true;
      _heir = _around?.._take(this);
      _counts.clear();
      total = 0;
      time = Duration.zero;
    }
    return _closed ? _heir?._counting : this;
  }

  /// The queries of the current request.
  int total = 0;

  /// The time they took.
  Duration time = Duration.zero;

  /// Runs [body] counting its queries.
  Future<T> run<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_key: this});

  /// Counts a query.
  void add(String sql, Duration duration) {
    final tally = _counting;
    if (tally == null) {
      return;
    }
    tally
      ..total += 1
      ..time += duration
      .._count(fingerprint(sql), 1);
  }

  void _count(String statement, int times) {
    final before = _counts[statement];
    if (before != null || _counts.length < _maxStatements) {
      _counts[statement] = (before ?? 0) + times;
    }
  }

  /// Ends the unit, named [route] and of the kind [method], and lists it when
  /// it is past a threshold of [config], or has [threshold] queries when that
  /// is given. Else its queries count for the unit [around] it. Its statements
  /// are forgotten either way: a zone that its work left behind keeps it.
  void _end(
    PulseRecorder recorder,
    PulseConfig config, {
    required String method,
    required String route,
    int? threshold,
    QueryTally? around,
  }) {
    final open = identical(_counting, this);
    _closed = true;
    _heir = null;
    final worst = this.worst;
    if (!open || worst == null) {
      return;
    }
    if (threshold != null
        ? total < threshold
        : worst.$2 < config.nPlusOneThreshold &&
              total < config.queryStormThreshold) {
      around?._take(this);
      _counts.clear();
      return;
    }
    recorder.recordStorm(
      method: method,
      route: route,
      statement: worst.$1,
      count: worst.$2,
      total: total,
      duration: time,
    );
    _counts.clear();
  }

  /// Counts the queries of [inner], a unit that ran inside this one.
  void _take(QueryTally inner) {
    final tally = _counting;
    if (tally == null) {
      return;
    }
    tally
      ..total += inner.total
      ..time += inner.time;
    inner._counts.forEach(tally._count);
  }

  /// The statement run most often, and how often.
  (String, int)? get worst {
    (String, int)? top;
    for (final MapEntry(:key, :value) in _counts.entries) {
      if (top == null || value > top.$2) {
        top = (key, value);
      }
    }
    return top;
  }

  /// [sql] with its literals replaced, to group similar queries. An
  /// application runs the same few statements over and over, so the last
  /// [fingerprintCacheSize] fingerprints are kept per isolate instead of
  /// running three regular expressions on every query.
  static String fingerprint(String sql) {
    final cached = _fingerprints[sql];
    if (cached != null) {
      return cached;
    }
    final computed = sql
        .replaceAll(_placeholder, '?')
        .replaceAll(_list, '(?)')
        .replaceAll(_space, ' ')
        .trim();
    if (_fingerprints.length >= fingerprintCacheSize) {
      // Statements built with inlined values never repeat: start over
      // rather than track recency on every hit.
      _fingerprints.clear();
    }
    _fingerprints[sql] = computed;
    return computed;
  }

  /// How many fingerprints [fingerprint] keeps per isolate.
  static const int fingerprintCacheSize = 512;

  static final Map<String, String> _fingerprints = <String, String>{};
}

/// The tallies of the work that is no request: of each job, each scheduled
/// task and each scope that the application names (`app.run(…, scope: 'poll')`,
/// `Container.runScoped`).
///
/// The scope itself is the unit. An event could name a job, but could not say
/// to which of the jobs that run side by side a query belongs; the scope is in
/// the zone of the query, and tells when it ends. A tally is made by the first
/// query of its scope: a unit without queries costs nothing.
///
/// A query counts for the innermost unit. One that ends below the thresholds
/// gives its queries to the unit around it, so that a request that runs a
/// `sync` job with one lookup for each of its rows is listed, as it was before
/// jobs were; one that is listed keeps them. So a query is listed once. A unit
/// that ends after the one around it (a scope that a request started and did
/// not wait for) gives it nothing: that one is listed, or not, by then.
///
/// The tallies are shared by the applications of the isolate, and a unit is
/// listed by the one whose scope it is: a scheduled command boots an
/// application of its own, which has ended when its task does.
final class _WorkTallies {
  _WorkTallies(this.recorder, this.config) {
    _configs[recorder] = config;
  }

  /// The thresholds of each application of the isolate, by its recorder.
  static final Expando<PulseConfig> _configs = Expando<PulseConfig>(
    'pulse thresholds',
  );

  final PulseRecorder recorder;
  final PulseConfig config;

  /// The names of the framework's own scopes, which are no unit by their name:
  /// a command, or the scope of a worker around its jobs (`job`), can last as
  /// long as the process. Nor is a scope in which a worker or the scheduler
  /// loops, whatever its name. A request is counted by [PulseMiddleware].
  static const Set<String> _framework = {
    'request',
    'job',
    'command',
    'schedule',
    'schema:diff',
  };

  /// A scope of the application that is open for longer is a loop rather than
  /// one turn of it: not listed, and its queries count for the unit around it,
  /// if there is one. (A job and a task end.)
  static const Duration _longestScope = Duration(hours: 1);

  /// Stands for no unit, so that each scope looks for its own only once.
  static final QueryTally _nobody = QueryTally().._closed = true;

  static final Expando<QueryTally> _tallies = Expando<QueryTally>('pulse work');

  /// The tally of the work that the current zone belongs to; null in a
  /// request itself, and outside of every scope.
  QueryTally? get current {
    final scope = Container.currentOrNull?.currentScope;
    if (scope == null) {
      return null;
    }
    // ignore: invalid_use_of_internal_member (the framework's own)
    if (identical(scope, Scope.looping)) {
      return _nobody;
    }
    if (scope.name == 'request') {
      return null;
    }
    return _tallies[scope] ??=
        // ignore: invalid_use_of_internal_member (the framework's own)
        _innermost(Scope.around.iterator) ?? _nobody;
  }

  /// The tally of the first unit among [scopes], from the innermost out.
  QueryTally? _innermost(Iterator<Scope> scopes, {Scope? within}) {
    while (scopes.moveNext()) {
      final scope = scopes.current;
      if (identical(scope, within)) {
        continue;
      }
      // ignore: invalid_use_of_internal_member (the framework's own)
      if (identical(scope, Scope.looping)) {
        return _nobody;
      }
      if (scope.name == 'request') {
        return QueryTally._request;
      }
      if (_tallies[scope] case final tally? when !identical(tally, _nobody)) {
        return tally;
      }
      // ignore: invalid_use_of_internal_member (the framework's own)
      final work = scope.work;
      if (work == null && _framework.contains(scope.name)) {
        continue;
      }
      if (scope.disposed) {
        // Its first query comes after its end.
        return _nobody;
      }
      return _tallies[scope] = _begin(
        scope,
        work,
        _innermost(scopes, within: scope),
      );
    }
    return null;
  }

  QueryTally _begin(Scope scope, String? work, QueryTally? around) {
    final tally = QueryTally();
    if (work == null) {
      tally
        // ignore: invalid_use_of_internal_member (the framework's own)
        .._until = scope.openedAt.add(_longestScope)
        .._around = around;
    }
    scope.onDispose(() {
      final owner = scope.container.resolved<PulseRecorder>() ?? recorder;
      final config = _configs[owner] ?? this.config;
      tally._end(
        owner,
        config,
        method: work == null
            ? 'SCOPE'
            : scope.name == 'schedule'
            ? 'TASK'
            : 'JOB',
        route: work ?? scope.name,
        threshold: config.workQueryThreshold,
        around: around,
      );
    });
    return tally;
  }
}

/// Records requests for the dashboard.
final class PulseMiddleware implements Middleware {
  /// Records into [recorder] with [config], skipping the paths in except.
  const PulseMiddleware(this.recorder, this.config, {required this.except});

  /// Receives the measurements.
  final PulseRecorder recorder;

  /// The Pulse settings.
  final PulseConfig config;

  /// The dashboard's path: its polling is not counted.
  final String except;

  @override
  Future<Response> handle(Request request, Next next) async {
    final path = request.path;
    // At `/` everything starts with it: only the dashboard's own polling.
    if (path == except ||
        (except == '/' ? path == '/api/stats' : path.startsWith('$except/'))) {
      return next(request);
    }
    final stopwatch = Stopwatch()..start();
    recorder.requestStarted();
    var status = 500;
    final tally = QueryTally().._ofRequest = true;
    try {
      final response = await tally.run(() => next(request));
      status = response.status;
      return response;
    } finally {
      final elapsed = stopwatch.elapsed;
      tally._end(
        recorder,
        config,
        method: request.method,
        route: request.route?.path ?? 'unmatched',
      );
      recorder.recordRequest(
        method: request.method,
        route: request.route?.path ?? 'unmatched',
        status: status,
        duration: elapsed,
        slow: elapsed >= config.slowRequestThreshold,
      );
    }
  }
}

/// The writes of one recorder, one at a time.
final class _Writer {
  Future<void>? _running;
  Future<void>? _queued;

  /// The publish timer, while one is set.
  Timer? _timer;

  /// What the publish timer runs: a write or a report; none without a
  /// storage and a supervisor.
  void Function()? arm;

  /// How long after a recording the publish timer writes.
  Duration publishEvery = const Duration(seconds: 5);

  /// Whether the application stopped: nothing more is written but the
  /// last write, which may start until [_lastBy] runs out.
  bool closed = false;

  Stopwatch? _sinceClose;
  Duration _lastBy = Duration.zero;

  /// The stop: no more timer, and the last write may start [within] from
  /// now; a write still queued then never starts (the connections are
  /// closed).
  void close({required Duration within}) {
    closed = true;
    _sinceClose = Stopwatch()..start();
    _lastBy = within;
    _timer?.cancel();
    _timer = null;
  }

  /// Sets the publish timer, unless one is set or the application
  /// stopped. Not the caller's zone: the timer outlives a request.
  void schedule() {
    final write = arm;
    if (closed || write == null) {
      return;
    }
    _timer ??= Zone.root.run(
      () => Timer(publishEvery, () {
        _timer = null;
        write();
      }),
    );
  }

  /// Whether the last write failed (its warning is logged).
  bool failing = false;

  /// Whether a write may start now: before the stop, or the last one
  /// within its time.
  bool get _mayStart {
    final since = _sinceClose;
    return since == null || since.elapsed < _lastBy;
  }

  /// Runs [write] now, or after the running one; while one waits, a
  /// further call joins it. After the stop, a write (only the last is
  /// asked for then) starts only within the time [close] gave.
  Future<void> run(Future<void> Function() write) {
    if (_queued case final queued?) {
      return queued;
    }
    if (_running case final running?) {
      return _queued = running.then((_) {
        _queued = null;
        return _start(write);
      });
    }
    return _start(write);
  }

  Future<void> _start(Future<void> Function() write) {
    if (!_mayStart) {
      return Future<void>.value();
    }
    return _running = write().whenComplete(() => _running = null);
  }
}

/// A dashboard read found the application's transaction unusable, for
/// example when PostgreSQL refused its savepoint or a MySQL deadlock
/// rolled back the transaction. Transaction retries depend on [cause].
final class PulseTransactionEndedException implements TransactionFailure {
  /// The dashboard read failed with [cause] on [connections].
  PulseTransactionEndedException(List<String> connections, this.cause)
    : connections = List.unmodifiable(connections);

  /// The connections whose application transaction is unusable.
  final List<String> connections;

  /// The error of the read, or of the savepoint it ran in.
  @override
  final Object cause;

  @override
  String toString() =>
      'PulseTransactionEndedException: the transaction on '
      '${connections.join(', ')} ended under a Pulse dashboard read: $cause';
}
