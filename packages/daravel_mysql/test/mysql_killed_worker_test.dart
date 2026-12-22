// #207: a worker the supervisor kills while a request holds a MySQL or MariaDB
// row lock inside a transaction. Killing an isolate leaves its sockets
// open for as long as the process lives, so its session kept the
// transaction and the lock until the supervisor ended it.
@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://root:secret@127.0.0.1:3306/daravel_test`; skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

DatabaseConfig _databases() {
  final uri = Uri.parse(_url!);
  final user = uri.userInfo.split(':');
  return DatabaseConfig(
    defaultConnection: 'mysql',
    connections: {
      'mysql': ConnectionConfig(
        driver: 'mysql',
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
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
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

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;

  late DatabaseManager db;
  setUp(() async {
    if (skip != null) {
      return;
    }
    db = DatabaseManager(
      _databases(),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    );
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

  /// Whether row 1 is locked by another session: a `NOWAIT` lock fails.
  Future<bool> locked() async {
    try {
      await db.transaction(() async {
        await (await db.executor()).select('$_lock NOWAIT');
      });
      return false;
    } on Object {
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
    'a worker killed by a rolling restart while a request holds a row lock '
    'in a transaction leaves no session holding it',
    () async {
      final schema = (await (await db.connection()).select(
        'SELECT @@performance_schema AS p',
      )).single['p'];
      if ('$schema' != '1') {
        // No tag can be read back: such a session is never killed.
        markTestSkipped('performance_schema is off');
        return;
      }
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
