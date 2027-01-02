// #207: killing a worker isolate leaves its sockets open for as long as
// the process lives, and its database sessions with their transactions and
// locks. Workers report their sessions; the supervisor ends those of a
// worker it kills or that dies without draining. The database here is a
// fake driver whose session is "open" until it closes; the PostgreSQL and
// MySQL locks themselves are in daravel_mysql's
// supervisor_kill_sessions_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/side_by_side.dart';
import 'support/free_port.dart';

/// Set per isolate: each worker's session id differs.
final String bootId = '${Random().nextInt(1 << 32)}';

/// A connection whose server session is open from [connect] to [close].
/// One [held] in a transaction keeps its isolate alive, as its socket does,
/// and fails to close: the worker then reports that it drained, and stays
/// until it is killed.
final class _HeldDriver implements SessionTerminatingDriver {
  _HeldDriver(this.name);

  static _HeldDriver? current;

  /// What [terminateSession] was asked, in the isolate it ran in.
  static final List<String> terminated = [];

  /// Whether a pooler is in between: no session is the one it was.
  static bool reassigned = false;

  @override
  final String name;

  bool _open = false;
  RawReceivePort? _socket;
  bool _stuck = false;

  /// How many server sessions the pool holds while open.
  int sessions = 1;

  /// Keeps the isolate alive without holding the connection: it closes at
  /// the drain, and the worker stays until it is killed.
  static RawReceivePort? lingering;

  /// Fails to close, without keeping its isolate alive: the worker drains
  /// and ends on its own, with the session still listed in its reports.
  void stick() => _stuck = true;

  /// Held in a transaction that never ends.
  void hold() => _socket ??= RawReceivePort();

  @override
  bool get isConnected => _open;

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<void> connect() async {
    _open = true;
    current = this;
  }

  @override
  Future<void> close() async {
    if (_socket != null || _stuck) {
      throw StateError('a transaction holds the connection');
    }
    _open = false;
  }

  @override
  List<String> sessionIds() => [
    if (_open)
      for (var i = 0; i < sessions; i++)
        // As a driver's id: the number, then what tells it apart.
        '${i == 0 ? 'session-$bootId' : 'session-$bootId-$i'}:tag:$_dbUser',
  ];

  @override
  Future<bool> terminateSession(String id, {bool Function()? proceed}) async {
    terminated.add('$name $id');
    if (reassigned) {
      throw const SessionReassignedException('another client');
    }
    return true;
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => const [];

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async =>
      0;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
    String? sequence,
  ]) async => null;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(this);
}

/// A SQLite file: only a restart of the process releases its lock.
final String liteFile =
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'daravel_kill_sessions_$pid.sqlite';

DatabaseConfig _databases(Env _) => DatabaseConfig(
  defaultConnection: 'held',
  connections: {
    'held': ConnectionConfig(driver: 'held', database: 'app'),
    'lite': ConnectionConfig(driver: 'sqlite', database: liteFile),
    'memory': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
  },
);

/// Deletes [liteFile] and what SQLite wrote beside it. Windows refuses while
/// a handle is open, and that of a killed isolate can close only after the
/// kill: tried again for 10 seconds, then left to the temporary directory.
Future<void> deleteLiteFile() async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  for (final suffix in ['', '-wal', '-shm']) {
    final file = File('$liteFile$suffix');
    while (file.existsSync()) {
      try {
        file.deleteSync();
      } on FileSystemException {
        if (!Platform.isWindows) {
          rethrow;
        }
        if (DateTime.now().isAfter(deadline)) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }
}

/// Opens the connection while it boots, then never finishes booting.
final class _HangingBoot extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    await container.make<DatabaseManager>().connection();
    await Completer<void>().future;
  }
}

ApplicationBuilder _base() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing'})
        .withConfig<DatabaseConfig>(_databases)
        .withDatabaseDriver('held', (name, _) => _HeldDriver(name))
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            // Opens it, and it will not close.
            ..get('/stuck', (_) async {
              await App.make<DatabaseManager>().connection();
              _HeldDriver.current!.stick();
              return 'stuck';
            })
            // Opens it and never answers, holding it ("in a transaction").
            ..get('/hold', (_) async {
              await App.make<DatabaseManager>().connection();
              _HeldDriver.current!.hold();
              await Completer<void>().future;
              return 'never';
            })
            // Opens the SQLite file and an in-memory database, and, once
            // they are reported, blocks its isolate: it never drains, so
            // they are still open when it is killed.
            ..get('/lite', (_) async {
              final db = App.make<DatabaseManager>();
              await db.connection('lite');
              await db.connection('memory');
              await Future<void>.delayed(
                Supervisor.sessionReportInterval + const Duration(seconds: 1),
              );
              for (;;) {}
            })
            // Opens it and the SQLite file, and never answers, but holds
            // neither: both close at the drain, and the isolate stays
            // until it is killed.
            ..get('/linger', (_) async {
              final db = App.make<DatabaseManager>();
              await db.connection('lite');
              await db.connection();
              _HeldDriver.lingering ??= RawReceivePort();
              await Completer<void>().future;
              return 'never';
            })
            // Holds three sessions of one connection.
            ..get('/many', (_) async {
              await App.make<DatabaseManager>().connection();
              _HeldDriver.current!
                ..sessions = 3
                ..hold();
              await Completer<void>().future;
              return 'never';
            })
            // The isolate dies, holding nothing.
            ..get('/die', (_) async {
              Isolate.current.kill(priority: Isolate.immediate);
              return 'never';
            })
            // Opens it, then the isolate dies.
            ..get('/crash', (_) async {
              await App.make<DatabaseManager>().connection();
              Isolate.current.kill(priority: Isolate.immediate);
              return 'never';
            }),
        );

Application workerApp() => _base().create();

/// The supervisor `serveWith` started, from its hook.
Supervisor? hooked;

/// Through `serveWith`, which ends the sessions with a database manager
/// of the main isolate, from the application's own configuration.
Application servedApp() => _base()
    .withEnv(const {'APP_ENV': 'testing', 'SHUTDOWN_TIMEOUT': '500ms'})
    .withSupervisorHook((_, supervisor) {
      hooked = supervisor;
      return null;
    })
    .create();

/// As [servedApp], with `DB_TERMINATE_ORPHANED_SESSIONS=false`.
Application servedWithoutEndingApp() => _base()
    .withEnv(const {
      'APP_ENV': 'testing',
      'SHUTDOWN_TIMEOUT': '500ms',
      'DB_TERMINATE_ORPHANED_SESSIONS': 'false',
    })
    .withSupervisorHook((_, supervisor) {
      hooked = supervisor;
      return null;
    })
    .create();

/// As [servedApp], with embedded workers: one that holds the connection in a
/// transaction and does not hear that it is to stop, one that opens it and
/// dies, and one that ends when it is told to.
Application embeddingApp() => _base()
    .withEnv(const {'APP_ENV': 'testing', 'SHUTDOWN_TIMEOUT': '1500ms'})
    .withSupervisorHook((_, supervisor) {
      hooked = supervisor;
      return null;
    })
    .withEmbeddedWorker('holder', (app, _) async {
      await app.container.make<DatabaseManager>().connection();
      _HeldDriver.current!.hold();
      return Completer<int>().future;
    })
    .withEmbeddedWorker('crasher', (app, _) async {
      await app.container.make<DatabaseManager>().connection();
      await Future<void>.delayed(
        Supervisor.sessionReportInterval + const Duration(seconds: 1),
      );
      Isolate.current.kill(priority: Isolate.immediate);
      return Completer<int>().future;
    })
    .withEmbeddedWorker('closer', (app, control) async {
      await app.container.make<DatabaseManager>().connection();
      await control.stopping;
      return 0;
    })
    // Opens the connection only once it is told to stop, and holds it.
    .withEmbeddedWorker('late', (app, control) async {
      await control.stopping;
      await app.container.make<DatabaseManager>().connection();
      _HeldDriver.current!.hold();
      return Completer<int>().future;
    })
    // Ends at once, and its connection fails to close.
    .withEmbeddedWorker('stuck', (app, _) async {
      await app.container.make<DatabaseManager>().connection();
      _HeldDriver.current!.stick();
      return 0;
    })
    .create();

/// Opens the connection while it boots and holds it: the worker is ready,
/// and is killed at the stop.
final class _HoldingBoot extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    await container.make<DatabaseManager>().connection();
    _HeldDriver.current!.hold();
  }
}

Application holdingApp() => _base().withProviders([_HoldingBoot()]).create();

/// Opens the SQLite file while it boots, then never finishes booting.
final class _HangingLiteBoot extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    await container.make<DatabaseManager>().connection('lite');
    await Completer<void>().future;
  }
}

Application hangingLiteApp() =>
    _base().withProviders([_HangingLiteBoot()]).create();

Application hangingApp() => _base().withProviders([_HangingBoot()]).create();

/// The database user in the ids of the fake sessions.
const String _dbUser = 'secret_db_user';

/// Lets the cases that share a static run one after the other.
final class _Turns {
  Future<void> _last = Future.value();

  /// Waits for the turn of the case this runs in: until it is torn down.
  Future<void> take() {
    final before = _last;
    final over = Completer<void>();
    _last = over.future;
    addTearDown(over.complete);
    return before;
  }
}

/// Of those that leave what they saw in [hooked] and in [_HeldDriver].
final _Turns _served = _Turns();

void main() =>
    sideBySide('the sessions of killed workers', atOnce: 10, killedWorkers);

void killedWorkers(Cases cases) {
  // Alone are those of the one [liteFile], and one that holds this isolate up.
  final Cases(:test, :long, :alone, :setUp, :tearDown) = cases;
  late int port;
  final log = MemoryHandler();
  setUp(() async => port = await freePort());

  /// What the supervisor was asked to end.
  final List<String> ended = [];

  Future<bool> endSession(
    String connection,
    String id,
    bool Function() proceed,
  ) async {
    ended.add('$connection $id');
    return true;
  }

  // #981: a session is named by its number, never by its whole id.
  tearDown(
    () => expect(
      log.records.map((r) => r.message),
      isNot(contains(contains(_dbUser))),
    ),
  );

  Supervisor makeSupervisor({
    Application Function() factory = workerApp,
    bool terminates = true,
    Future<bool> Function(
      String connection,
      String id,
      bool Function() proceed,
    )?
    terminate,
    Duration readyTimeout = const Duration(seconds: 60),
  }) {
    final started = Supervisor(
      factory,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 1,
        handleSignals: false,
        shutdownTimeout: const Duration(milliseconds: 500),
        readyTimeout: readyTimeout,
      ),
      logger: Logger(handlers: [log]),
      terminateSession: terminates ? terminate ?? endSession : null,
    );
    addTearDown(started.stop);
    addTearDown(
      () => printOnFailure(
        log.records.map((r) => '${r.level.name} ${r.message}').join('\n'),
      ),
    );
    return started;
  }

  /// Requests [path] without waiting for an answer that may never come.
  void request(String path) {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    unawaited(
      client
          .get('127.0.0.1', port, path)
          .then((request) => request.close())
          .then<void>((response) => response.drain<void>(), onError: (_) {}),
    );
  }

  /// Waits past a session report ([Supervisor.sessionReportInterval]) of what
  /// a request opened just before, on a busy machine too.
  Future<void> reported() => Future<void>.delayed(
    Supervisor.sessionReportInterval + const Duration(milliseconds: 2500),
  );

  Future<void> until(bool Function() done, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Waits until a worker has been ready [times] times in all.
  Future<void> readyAgain({int times = 2}) => until(
    () =>
        log.records
            .where((r) => r.message.contains(' ready on port '))
            .length >=
        times,
    'a replacement ready',
  );

  test('a worker killed when its drain timed out in a rolling restart has '
      'the session it held ended', () async {
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/hold');
    await reported();
    await supervisor.rollingRestart();
    await until(() => ended.isNotEmpty, 'the session ended');
    expect(ended, [startsWith('held session-')]);
    expect(
      log.records.map((r) => r.message),
      contains(
        'Worker 0 killed after its drain timed out: termination requested '
        'for 1 of its 1 database session(s).',
      ),
    );
    expect(
      log.records.map((r) => r.message),
      isNot(contains(contains('SQLite'))),
      reason: 'no SQLite connection was open',
    );

    // Its replacement drains in time and ends on its own: what it still
    // lists is not open any more (its sockets are closed).
    ended.clear();
    await readyAgain();
    request('/stuck');
    await reported();
    await supervisor.rollingRestart();
    await readyAgain(times: 3);
    await reported();
    expect(ended, isEmpty, reason: 'the kill was the replaced worker\'s');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a worker killed when the stop timed out has the session it held '
      'ended', () async {
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/hold');
    await reported();
    await supervisor.stop();
    expect(ended, [startsWith('held session-')]);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a worker killed when it was not ready in time has the session it '
      'opened while it booted ended', () async {
    final supervisor = makeSupervisor(
      factory: hangingApp,
      readyTimeout: const Duration(seconds: 12),
    );
    await expectLater(supervisor.start(), throwsA(anything));
    await until(() => ended.isNotEmpty, 'the session ended');
    expect(ended, [startsWith('held session-')]);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a worker that crashed has its session ended', () async {
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/hold');
    await reported();
    final held = List.of(ended);
    request('/crash');
    await until(() => ended.isNotEmpty, 'the session ended');
    expect(held, isEmpty);
    expect(ended, [startsWith('held session-')]);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('serveWith ends a killed worker\'s sessions through the '
      'application\'s own database driver', () async {
    await _served.take();
    hooked = null;
    _HeldDriver.terminated.clear();
    final served = Application.serveWith(
      servedApp,
      host: '127.0.0.1',
      port: port,
      isolates: 2,
    );
    await until(() => hooked != null, 'the supervisor');
    request('/hold');
    await reported();
    await hooked!.rollingRestart();
    await until(() => _HeldDriver.terminated.isNotEmpty, 'the session ended');
    expect(_HeldDriver.terminated, [startsWith('held session-')]);
    await hooked!.stop();
    expect(await served, 0);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('serveWith ends the sessions of an embedded worker that is killed at '
      'the stop, before it returns', () async {
    await _served.take();
    hooked = null;
    _HeldDriver.terminated.clear();
    final served = Application.serveWith(
      embeddingApp,
      host: '127.0.0.1',
      port: port,
      isolates: 2,
      embedWorkers: ['holder'],
    );
    await until(() => hooked != null, 'the supervisor');
    await reported();
    await hooked!.stop();
    expect(await served, 0);
    expect(_HeldDriver.terminated, [startsWith('held session-')]);
  }, timeout: const Timeout(Duration(minutes: 1)));

  long('a pooler that a killed HTTP worker showed is known to the embedded '
      'workers: no session of the connection is ended any more', () async {
    await _served.take();
    hooked = null;
    _HeldDriver.terminated.clear();
    _HeldDriver.reassigned = true;
    addTearDown(() => _HeldDriver.reassigned = false);
    final served = Application.serveWith(
      embeddingApp,
      host: '127.0.0.1',
      port: port,
      isolates: 2,
      embedWorkers: ['holder'],
    );
    await until(() => hooked != null, 'the supervisor');
    request('/hold');
    await reported();
    await hooked!.rollingRestart();
    await until(() => _HeldDriver.terminated.isNotEmpty, 'the first ending');
    await hooked!.stop();
    expect(await served, 0);
    expect(_HeldDriver.terminated, hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 1)));

  /// The embedded worker [name] of [embeddingApp], started.
  Future<EmbeddedWorkers> embed(String name, {bool terminates = true}) async {
    final embedded = EmbeddedWorkers(
      embeddingApp,
      roles: const [],
      custom: [name],
      logger: Logger(handlers: [log]),
      terminateSession: terminates ? endSession : null,
      crashDelay: (_) => const Duration(minutes: 1),
    );
    addTearDown(() => embedded.stop(timeout: Duration.zero));
    await embedded.start();
    return embedded;
  }

  test('an embedded worker that dies while the server runs has its session '
      'ended', () async {
    await embed('crasher');
    await until(() => ended.isNotEmpty, 'the session ended');
    expect(ended, [startsWith('held session-')]);
  });

  test('so has one that ends by itself without having closed its '
      'connection', () async {
    await embed('stuck');
    // It is started again each time.
    await until(() => ended.length > 1, 'the sessions of two runs ended');
    expect(ended, everyElement(startsWith('held session-')));
    expect(ended.toSet(), hasLength(ended.length), reason: 'each once');
  });

  // It holds this isolate up, and with it all that would run beside it.
  alone('a report that is on its way when an embedded worker is killed counts, '
      'before stop() returns', () async {
    final embedded = await embed('late');
    await reported();
    final stopped = embedded.stop(timeout: const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Out of the timer's callback: that of the timeout is set only after it.
    final hop = ReceivePort()..sendPort.send(null);
    await hop.first;
    // This isolate hears of the report only after the timeout has passed.
    sleep(Supervisor.sessionReportInterval + const Duration(milliseconds: 700));
    await stopped;
    expect(ended, [startsWith('held session-')]);
  });

  test('an embedded worker that closed its connections at the stop has none '
      'of its sessions ended', () async {
    final embedded = await embed('closer');
    await reported();
    await embedded.stop();
    expect(embedded.wasForced, isFalse);
    expect(ended, isEmpty);
    expect(log.records.where((r) => r.message.contains('session')), isEmpty);
  });

  test('without terminateSession the sessions of a killed embedded worker are '
      'named in a warning', () async {
    final embedded = await embed('holder', terminates: false);
    await reported();
    await embedded.stop(timeout: const Duration(milliseconds: 500));
    expect(
      log.records.map((r) => r.message),
      contains(
        startsWith(
          'The embedded holder isolate killed at the stop with 1 database '
          'session(s) open; nothing ends them',
        ),
      ),
    );
  });

  test('a worker that drained in time and ended on its own has none of its '
      'sessions ended', () async {
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/stuck');
    await reported();
    // Its failed close is also reported as a failed replacement; the
    // round's result is not what this test is about.
    await supervisor.rollingRestart();
    await readyAgain();
    expect(
      log.records.map((r) => r.message),
      isNot(contains(contains('Killing worker'))),
      reason: 'drained, not killed',
    );
    // Its replacement dies holding nothing: what the drained worker
    // reported is not the replacement's.
    request('/die');
    await until(
      () => log.records.any((r) => r.message.contains('exited unexpectedly')),
      'the crash',
    );
    await reported();
    expect(ended, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a session that cannot be ended is logged as an error', () async {
    final supervisor = makeSupervisor(
      terminate: (_, _, _) async => throw StateError('server gone'),
    );
    await supervisor.start();
    request('/hold');
    await reported();
    await supervisor.rollingRestart();
    await until(
      () => log.records.any(
        (r) => r.message.contains('requested for 0 of its 1'),
      ),
      'the result',
    );
    expect(
      log.records.where((r) => r.level == LogLevel.error).map((r) => r.message),
      contains(
        allOf(
          startsWith('Could not end session session-'),
          endsWith('(held) of worker 0: Bad state: server gone'),
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  alone('a worker killed with a SQLite file open is named in a warning: '
      'only a restart releases the file lock', () async {
    addTearDown(deleteLiteFile);
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/lite');
    await reported();
    await supervisor.rollingRestart();
    await until(
      () => log.records.any((r) => r.message.contains('SQLite')),
      'the warning',
    );
    expect(
      log.records
          .where((r) => r.level == LogLevel.warning)
          .map((r) => r.message),
      contains(
        'Worker 0 killed after its drain timed out with the SQLite file of '
        'connection lite open: its lock is released only by a restart of '
        'the process.',
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  alone('a worker killed before it was ready with only a SQLite file open '
      'is named in a warning', () async {
    addTearDown(deleteLiteFile);
    final supervisor = makeSupervisor(
      factory: hangingLiteApp,
      readyTimeout: const Duration(seconds: 12),
    );
    await expectLater(supervisor.start(), throwsA(anything));
    await until(
      () => log.records.any((r) => r.message.contains('SQLite')),
      'the warning',
    );
    expect(
      log.records.map((r) => r.message),
      contains(
        'Worker 0 killed before it was ready with the SQLite file of '
        'connection lite open: its lock is released only by a restart of '
        'the process.',
      ),
    );
    expect(ended, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('without terminateSession a killed worker\'s sessions are named in a '
      'warning', () async {
    final supervisor = makeSupervisor(terminates: false);
    await supervisor.start();
    request('/hold');
    await reported();
    await supervisor.rollingRestart();
    await until(
      () => log.records.any((r) => r.message.contains('nothing ends them')),
      'the warning',
    );
    expect(
      log.records.map((r) => r.message),
      contains(
        'Worker 0 killed after its drain timed out with 1 database '
        'session(s) open; nothing ends them (no terminateSession; serveWith '
        'gives none with DB_TERMINATE_ORPHANED_SESSIONS=false), so their '
        'transactions and locks stay until the process exits.',
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('done completes only once the sessions of a worker killed at the '
      'stop are ended', () async {
    var finished = 0;
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) async {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        finished++;
        return true;
      },
    );
    await supervisor.start();
    request('/hold');
    await reported();
    int? atDone;
    unawaited(supervisor.done.then((_) => atDone = finished));
    await supervisor.stop();
    await supervisor.done;
    expect(atDone, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));

  long('an ending that outlives its 5 s wait and the 10 s after it ends '
      'nothing once the supervisor stopped, and done waits for it', () async {
    final gate = Completer<void>();
    bool? mayProceed;
    var hookEnded = false;
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) async {
        // The connection is acquired late (a pool that waited, a slow
        // server): the destructive statement comes after the wait.
        await gate.future;
        mayProceed = proceed();
        hookEnded = true;
        return mayProceed!;
      },
    );
    await supervisor.start();
    request('/hold');
    await reported();
    var doneFirst = false;
    unawaited(supervisor.done.then((_) => doneFirst = !hookEnded));
    // Not awaited: the stop returns with done.
    final stopping = supervisor.stop();
    // The supervisor gave up on the ending after its 5 s and the 10 s it
    // holds the connection's queue for it.
    await until(
      () => log.records.any(
        (r) => r.message.contains('still had no answer 15s after'),
      ),
      'the ending given up',
    );
    // The ending answers after the supervisor stopped: at done, or, when
    // done waits for it, once the stop has had a moment to be marked.
    await Future.any([
      supervisor.done,
      Future<void>.delayed(const Duration(seconds: 1)),
    ]);
    gate.complete();
    await stopping;
    await supervisor.done;
    expect(mayProceed, isFalse, reason: 'asked after the supervisor stopped');
    expect(doneFirst, isFalse, reason: 'done waited for the ending');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('done completes only once the sessions of a worker killed before it '
      'was ready are ended', () async {
    var finished = 0;
    final supervisor = makeSupervisor(
      factory: hangingApp,
      readyTimeout: const Duration(seconds: 12),
      terminate: (connection, id, proceed) async {
        await Future<void>.delayed(const Duration(seconds: 1));
        finished++;
        return true;
      },
    );
    int? atDone;
    unawaited(supervisor.done.then((_) => atDone = finished));
    await expectLater(supervisor.start(), throwsA(anything));
    await supervisor.stop();
    await supervisor.done;
    expect(atDone, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));

  alone('a worker that closed its connections at the drain and was killed '
      'afterwards has none of them ended, and no SQLite warning', () async {
    addTearDown(deleteLiteFile);
    final supervisor = makeSupervisor();
    await supervisor.start();
    request('/linger');
    await reported();
    await supervisor.rollingRestart();
    expect(
      log.records.map((r) => r.message),
      contains('Killing worker 0 after its drain timed out.'),
    );
    await reported();
    expect(ended, isEmpty, reason: 'its last report came after the close');
    expect(
      log.records.map((r) => r.message),
      isNot(contains(contains('SQLite'))),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('the sessions of one connection are ended one at a time', () async {
    var inFlight = 0;
    var most = 0;
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) async {
        most = max(most, ++inFlight);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        inFlight--;
        ended.add('$connection $id');
        return true;
      },
    );
    await supervisor.start();
    request('/many');
    await reported();
    await supervisor.rollingRestart();
    await until(() => ended.length == 3, 'the sessions ended');
    expect(most, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));

  long('after a session that was not ended in time, the others of its '
      'connection are not tried', () async {
    final asked = <String>[];
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) {
        asked.add(id);
        return Completer<bool>().future;
      },
    );
    await supervisor.start();
    request('/many');
    await reported();
    await supervisor.rollingRestart();
    await until(
      () => log.records.any(
        (r) => r.message.contains('requested for 0 of its 3'),
      ),
      'the result',
    );
    expect(asked, hasLength(1));
    expect(
      log.records.map((r) => r.message),
      contains(
        'Worker 0: connection held did not answer in time; its other 2 '
        'session(s) are left.',
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a session that changed hands (a pooler in between) is not ended: '
      'one warning, and no session of that connection is tried again, '
      'from this worker or a later one', () async {
    final asked = <String>[];
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) async {
        asked.add(id);
        throw const SessionReassignedException('another client has it now');
      },
    );
    await supervisor.start();
    request('/many');
    await reported();
    await supervisor.rollingRestart();
    bool results(int n) =>
        log.records
            .where(
              (r) => r.message.endsWith(
                'termination requested for 0 of its 3 database session(s) '
                '(3 left behind a pooler).',
              ),
            )
            .length >=
        n;
    await until(() => results(1), 'the result');
    expect(asked, hasLength(1));

    // The replacement holds sessions of the same connection: none is tried.
    await readyAgain();
    request('/many');
    await reported();
    await supervisor.rollingRestart();
    await until(() => results(2), 'the second result');
    expect(asked, hasLength(1));
    expect(
      log.records
          .where((r) => r.message.contains('pooler such as'))
          .map((r) => r.message),
      [
        'Worker 0: session ${asked.single.split(':').first} of connection '
            'held now serves '
            'another client (another client has it now): a pooler such as '
            'PgBouncer in transaction mode seems to be in between, so no '
            'session of connection held is ended from now on. Set '
            'DB_TERMINATE_ORPHANED_SESSIONS=false behind such a pooler.',
      ],
    );
    expect(
      log.records.where(
        (r) => r.level == LogLevel.error && r.message.contains('session'),
      ),
      isEmpty,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('the sessions of one connection name are ended one at a time across '
      'workers killed at once', () async {
    var inFlight = 0;
    var most = 0;
    final supervisor = Supervisor(
      holdingApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(milliseconds: 500),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(handlers: [log]),
      terminateSession: (connection, id, proceed) async {
        most = max(most, ++inFlight);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        inFlight--;
        ended.add('$connection $id');
        return true;
      },
    );
    addTearDown(supervisor.stop);
    await supervisor.start();
    await reported();
    await supervisor.stop();
    expect(ended, hasLength(2), reason: 'both workers held one');
    expect(most, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));

  /// Two workers holding a session of connection held each, stopped at
  /// once: their endings queue on the name, the first answering as
  /// [first] does.
  Future<List<String>> twoKilledAtOnce(Future<bool> Function() first) async {
    final asked = <String>[];
    final supervisor = Supervisor(
      holdingApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(milliseconds: 500),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(handlers: [log]),
      terminateSession: (connection, id, proceed) {
        asked.add(id);
        return asked.length == 1 ? first() : Future.value(true);
      },
    );
    addTearDown(supervisor.stop);
    addTearDown(
      () => printOnFailure(
        log.records.map((r) => '${r.level.name} ${r.message}').join('\n'),
      ),
    );
    await supervisor.start();
    await reported();
    await supervisor.stop();
    return asked;
  }

  test(
    'a reassignment told after the 5 s wait is still recorded and '
    'warned of, and the next ending of that connection waits for it',
    () async {
      final asked = await twoKilledAtOnce(() async {
        await Future<void>.delayed(const Duration(milliseconds: 5500));
        throw const SessionReassignedException('another client has it now');
      });
      expect(
        asked,
        hasLength(1),
        reason: 'the second worker\'s session waited, then was left',
      );
      expect(
        log.records.map((r) => r.message),
        contains(contains('now serves another client (another client has it')),
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('a reassignment thrown at once, not through the ending\'s future, '
      'is recorded too: the next ending of that connection is left', () async {
    final asked = await twoKilledAtOnce(
      () => throw const SessionReassignedException('another client has it now'),
    );
    expect(asked, hasLength(1));
    expect(
      log.records.map((r) => r.message),
      contains(contains('now serves another client (another client has it')),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a timeout thrown at once is an ending that did not answer: logged, '
      'and the next ending of that connection goes on', () async {
    final asked = await twoKilledAtOnce(() => throw TimeoutException('now'));
    expect(asked, hasLength(2));
    final errors = log.records
        .where((r) => r.level == LogLevel.error)
        .map((r) => r.message);
    expect(errors, contains(contains('no answer within 5s')));
    expect(
      errors,
      isNot(contains(contains('Ending the sessions of worker'))),
      reason: 'the ending itself did not fail',
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  long('an ending that answers once its connection was given up (its 5 s '
      'and the 10 s after) ends nothing, though the supervisor still '
      'serves', () async {
    final gate = Completer<void>();
    final mayProceed = Completer<bool>();
    final supervisor = makeSupervisor(
      terminate: (connection, id, proceed) async {
        await gate.future;
        mayProceed.complete(proceed());
        return mayProceed.future;
      },
    );
    await supervisor.start();
    request('/hold');
    await reported();
    unawaited(supervisor.rollingRestart());
    await until(
      () => log.records.any(
        (r) => r.message.contains('still had no answer 15s after'),
      ),
      'the ending given up',
    );
    gate.complete();
    expect(
      await mayProceed.future,
      isFalse,
      reason: 'its connection was given up while the supervisor serves',
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  long('an ending that never answers stops the endings of its connection: '
      'the next waits for it, then is left', () async {
    final asked = await twoKilledAtOnce(() => Completer<bool>().future);
    expect(asked, hasLength(1));
    expect(
      log.records.map((r) => r.message),
      contains(contains('no session of connection held is ended from now on')),
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('serveWith with DB_TERMINATE_ORPHANED_SESSIONS=false gives the '
      'supervisor nothing to end sessions with', () async {
    await _served.take();
    hooked = null;
    final served = Application.serveWith(
      servedWithoutEndingApp,
      host: '127.0.0.1',
      port: port,
      isolates: 2,
    );
    await until(() => hooked != null, 'the supervisor');
    expect(hooked!.terminateSession, isNull);
    await hooked!.stop();
    expect(await served, 0);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
