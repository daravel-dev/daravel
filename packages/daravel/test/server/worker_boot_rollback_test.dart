// A worker isolate that fails to boot closes what its earlier providers
// opened before it counts as failed (#995): the supervisor, which only
// kills the isolate, would leave its database sessions open for as long as
// the process lives.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// What the workers did, one line each: they are other isolates.
final String traceFile =
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'daravel_worker_rollback_$pid';

/// While this file is there, a worker does not boot.
final String brokenFile = '$traceFile.broken';

/// While this file is there, a session does not close.
final String stuckFile = '$traceFile.stuck';

/// While this file is there, a provider takes three seconds to shut down.
final String slowFile = '$traceFile.slow';

/// Blocks the worker for [time]: a timer of it can fire seconds late in the
/// process of `dart test`. When an isolate cancels its only timer (each test
/// of the suites beside this one does, with its timeout), Dart 3.14 can put
/// the timer of another isolate behind a later one (dart-lang/sdk#65320).
/// The supervisor then gave up on a worker that still waited here.
void _hold(Duration time) => sleep(time);

void _trace(String line) =>
    File(traceFile)
        .writeAsStringSync('$line\n', mode: FileMode.append, flush: true);

final class _SessionDriver implements SessionTerminatingDriver {
  bool _open = false;

  @override
  String get name => 'fake';

  // Read by each report of the worker's sessions.
  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  bool get isConnected => _open;

  @override
  Future<void> connect() async {
    _open = true;
    _trace('session opened');
  }

  @override
  Future<void> close() async {
    if (File(stuckFile).existsSync()) {
      _trace('session kept');
      throw StateError('the connection does not close');
    }
    // Slower than a message to the supervisor.
    _hold(const Duration(milliseconds: 200));
    _open = false;
    _trace('session closed');
  }

  @override
  List<String> sessionIds() => [if (_open) 'session'];

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _OpensSession extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    await container.make<DatabaseManager>().connection('fake');
  }
}

final class _StartsTimer extends ServiceProvider {
  Timer? _timer;

  @override
  void boot(Container container) =>
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {});

  @override
  Future<void> shutdown(Container container) async {
    _timer?.cancel();
    if (File(slowFile).existsSync()) {
      _hold(const Duration(seconds: 3));
    }
    _trace('timer stopped');
  }
}

final class _FailsWhenBroken extends ServiceProvider {
  @override
  void boot(Container container) {
    if (File(brokenFile).existsSync()) {
      throw StateError('the third provider fails');
    }
  }
}

Application app() => Application.configure(basePath: Directory.systemTemp.path)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'fake',
      'DB_DATABASE': 'x',
      'LOG_CHANNEL': 'null',
    })
    .withDatabaseConnection(
      'fake',
      (_) => const ConnectionConfig(driver: 'fake', database: 'x'),
    )
    .withDatabaseDriver('fake', (_, _) => _SessionDriver())
    .withProviders([_OpensSession(), _StartsTimer(), _FailsWhenBroken()])
    .create();

void main() {
  void clean() {
    for (final path in [traceFile, brokenFile, stuckFile, slowFile]) {
      if (File(path).existsSync()) {
        File(path).deleteSync();
      }
    }
  }

  setUp(clean);
  tearDown(clean);

  late MemoryHandler log;
  late List<String> terminated;

  Future<Supervisor> supervisor({
    Duration readyTimeout = const Duration(seconds: 60),
  }) async {
    log = MemoryHandler();
    terminated = [];
    final made = Supervisor(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 1,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: readyTimeout,
      ),
      logger: Logger(handlers: [log]),
      terminateSession: (connection, id, proceed) async {
        terminated.add('$connection $id');
        return true;
      },
    );
    addTearDown(made.stop);
    return made;
  }

  final throwsWhy = throwsA(
    isA<StateError>().having(
      (e) => e.message,
      'message',
      contains('the third provider fails'),
    ),
  );

  test('a worker that fails to boot closes what it opened before the '
      'supervisor ends it', () async {
    File(brokenFile).writeAsStringSync('');
    final server = await supervisor();
    await expectLater(server.start(), throwsWhy);
    expect(File(traceFile).readAsLinesSync(), [
      'session opened',
      'timer stopped',
      'session closed',
    ]);
    await server.done.timeout(const Duration(seconds: 10));
    // Closed by the worker: the supervisor has none to end from outside.
    expect(terminated, isEmpty);
    expect(log.hasLogged(LogLevel.warning, 'session'), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a session that a worker which failed to boot does not close is ended '
      'from outside, however short it was open', () async {
    File(brokenFile).writeAsStringSync('');
    File(stuckFile).writeAsStringSync('');
    final server = await supervisor();
    await expectLater(server.start(), throwsWhy);
    await server.done.timeout(const Duration(seconds: 10));
    expect(File(traceFile).readAsLinesSync(), contains('session kept'));
    expect(terminated, ['fake session']);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('why a worker did not boot is told, also when what it opened takes '
      'longer to close than the ready timeout', () async {
    File(brokenFile).writeAsStringSync('');
    File(slowFile).writeAsStringSync('');
    final server = await supervisor(readyTimeout: const Duration(seconds: 2));
    await expectLater(server.start(), throwsWhy);
    expect(File(traceFile).readAsLinesSync(), [
      'session opened',
      'timer stopped',
      'session closed',
    ], reason: 'it is not killed while it closes');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a rolling restart leaves a worker alone that still closes what its '
      'failed boot had opened (#1040)', () async {
    final server = await supervisor();
    await server.start();
    File(brokenFile).writeAsStringSync('');
    File(slowFile).writeAsStringSync('');
    WorkerRestartStatus status(RollingRestart round) =>
        round.workers.single.status;
    expect(status(await server.rollingRestart()), WorkerRestartStatus.failed);
    // Its replacement failed and takes three seconds to close.
    expect(status(await server.rollingRestart()), WorkerRestartStatus.skipped);
    // Its failure still counts, and waits before the next start.
    final waited = Stopwatch()..start();
    while (!log.hasLogged(LogLevel.warning, 'exited unexpectedly')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 20)));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
