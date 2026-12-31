// #207: a worker the supervisor kills while a request holds a PostgreSQL
// row lock inside a transaction. Killing an isolate leaves its sockets
// open for as long as the process lives, so its session kept the
// transaction and the lock until the supervisor ended it.
@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_PG=postgres://daravel:secret@127.0.0.1:5432/daravel_test`; skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_PG'];

DatabaseConfig _databases() {
  final uri = Uri.parse(_url!);
  final user = uri.userInfo.split(':');
  return DatabaseConfig(
    defaultConnection: 'pgsql',
    connections: {
      'pgsql': ConnectionConfig(
        driver: 'pgsql',
        host: uri.host,
        port: uri.port,
        database: uri.pathSegments.first,
        username: Uri.decodeComponent(user.first),
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      ),
    },
  );
}

const _lock = 'SELECT id FROM kill_locks WHERE id = 1 FOR UPDATE';

/// A worker's application: `/hold` locks row 1 inside a transaction and
/// never answers.
Application _workerApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing'})
        .withConfig<DatabaseConfig>((_) => _databases())
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router.get('/hold', (_) async {
            final db = App.make<DatabaseManager>();
            await db.transaction(() async {
              await (await db.executor()).select(_lock);
              await Completer<void>().future;
            });
            return 'never';
          }),
        )
        .create();

/// An embedded worker that locks row 1 inside a transaction and never ends.
Application _embeddedApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing'})
        .withConfig<DatabaseConfig>((_) => _databases())
        .withLogLevel(LogLevel.critical)
        .withEmbeddedWorker('holder', (app, _) async {
          final db = app.container.make<DatabaseManager>();
          await db.transaction(() async {
            await (await db.executor()).select(_lock);
            await Completer<void>().future;
          });
          return 0;
        })
        .create();

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;

  late DatabaseManager db;
  setUp(() async {
    if (skip != null) {
      return;
    }
    db = DatabaseManager(_databases());
    final driver = await db.connection();
    await driver.execute('DROP TABLE IF EXISTS kill_locks');
    await driver.execute('CREATE TABLE kill_locks (id INT PRIMARY KEY)');
    await driver.execute('INSERT INTO kill_locks (id) VALUES (1)');
  });
  tearDown(() async {
    if (skip == null) {
      await (await db.connection()).execute('DROP TABLE IF EXISTS kill_locks');
      await db.closeAll();
    }
  });

  /// Whether row 1 is locked by another session: a `NOWAIT` lock is refused
  /// (55P03). Any other failure is one of the test.
  Future<bool> locked() async {
    try {
      await db.transaction(() async {
        await (await db.executor()).select('$_lock NOWAIT');
      });
      return false;
    } on QueryException catch (error) {
      if (!'$error'.contains('55P03')) {
        rethrow;
      }
      return true;
    }
  }

  Future<void> until(Future<bool> Function() done, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!await done()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for $what');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  test(
    'an embedded worker killed at the stop while it holds a row lock in a '
    'transaction leaves no session holding it',
    () async {
      final embedded = EmbeddedWorkers(
        _embeddedApp,
        roles: const [],
        custom: const ['holder'],
        logger: Logger(minimumLevel: LogLevel.critical),
        terminateSession: (connection, id, proceed) =>
            db.terminateSession(connection, id, proceed: proceed),
      );
      await embedded.start();
      await until(locked, 'the lock');
      // Past a session report.
      await Future<void>.delayed(
        Supervisor.sessionReportInterval + const Duration(milliseconds: 700),
      );
      await embedded.stop(timeout: const Duration(milliseconds: 500));
      expect(embedded.wasForced, isTrue);
      await until(() async => !await locked(), 'the lock to be released');
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'a worker killed by a rolling restart while a request holds a row lock '
    'in a transaction leaves no session holding it',
    () async {
      final log = MemoryHandler();
      addTearDown(
        () => printOnFailure(
          log.records.map((r) => '${r.level.name} ${r.message}').join('\n'),
        ),
      );
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      await server.close();
      final supervisor = Supervisor(
        _workerApp,
        ServeOptions(
          host: '127.0.0.1',
          port: port,
          isolates: 1,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 1),
          readyTimeout: const Duration(seconds: 60),
        ),
        logger: Logger(handlers: [log]),
        terminateSession: (connection, id, proceed) =>
            db.terminateSession(connection, id, proceed: proceed),
      );
      await supervisor.start();
      addTearDown(supervisor.stop);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      unawaited(
        client
            .get('127.0.0.1', port, '/hold')
            .then((request) => request.close())
            .then<void>((response) => response.drain<void>(), onError: (_) {}),
      );
      await until(locked, 'the lock');
      // Past a session report.
      await Future<void>.delayed(
        Supervisor.sessionReportInterval + const Duration(milliseconds: 700),
      );

      await supervisor.rollingRestart();
      await until(() async => !await locked(), 'the lock released');
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
