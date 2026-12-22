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

void _trace(String line) =>
    File(traceFile)
        .writeAsStringSync('$line\n', mode: FileMode.append, flush: true);

final class _SessionDriver implements SessionTerminatingDriver {
  bool _open = false;

  @override
  String get name => 'fake';

  @override
  bool get isConnected => _open;

  @override
  Future<void> connect() async {
    _open = true;
    _trace('session opened');
  }

  @override
  Future<void> close() async {
    // Slower than a message to the supervisor.
    await Future<void>.delayed(const Duration(milliseconds: 200));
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
    // Long enough for the worker to have reported it.
    await Future<void>.delayed(
      Supervisor.sessionReportInterval + const Duration(milliseconds: 300),
    );
  }
}

final class _StartsTimer extends ServiceProvider {
  Timer? _timer;

  @override
  void boot(Container container) =>
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {});

  @override
  void shutdown(Container container) {
    _timer?.cancel();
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
    for (final path in [traceFile, brokenFile]) {
      if (File(path).existsSync()) {
        File(path).deleteSync();
      }
    }
  }

  setUp(clean);
  tearDown(clean);

  test('a worker that fails to boot closes what it opened before the '
      'supervisor hears of it', () async {
    File(brokenFile).writeAsStringSync('');
    final log = MemoryHandler();
    final terminated = <String>[];
    final supervisor = Supervisor(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 1,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(handlers: [log]),
      terminateSession: (connection, id, proceed) async {
        terminated.add(id);
        return true;
      },
    );
    await expectLater(
      supervisor.start(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('the third provider fails'),
        ),
      ),
    );
    expect(File(traceFile).readAsLinesSync(), [
      'session opened',
      'timer stopped',
      'session closed',
    ]);
    await supervisor.done.timeout(const Duration(seconds: 10));
    // Closed by the worker: the supervisor has none to end from outside.
    expect(terminated, isEmpty);
    expect(log.hasLogged(LogLevel.warning, 'session'), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
