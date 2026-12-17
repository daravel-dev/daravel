// Blueprint #177: the isolates of a server are handed the numbers that
// APP_ISOLATES=auto and DB_POOL_SIZE=auto stand for, rather than sizing
// them again (where a worker would not know its server's pool was sized).
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// `APP_ISOLATES` and the pool of the default connection of [app].
String sizingOf(Application app) {
  final db = app.config.section<DatabaseConfig>();
  return '${app.env.maybeString('APP_ISOLATES')} '
      '${db.connections[db.defaultConnection]!.options['pool']}';
}

/// Where the embedded worker writes [sizingOf] its application.
final String report =
    '${Directory.systemTemp.path}/daravel-sizing-handed-$pid.txt';

Future<int> _probe(Application app, EmbeddedControl control) async {
  File(report).writeAsStringSync(sizingOf(app));
  await control.stopping;
  return 0;
}

/// Top level: sent to the isolates. On its own it would size itself as a
/// command: its pool of DB_POOL_SIZE=auto is 10.
Application sizedApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_CONNECTION': 'pgsql',
          'APP_ISOLATES': 'auto',
          'DB_POOL_SIZE': 'auto',
        })
        .withLogLevel(LogLevel.critical)
        .withEmbeddedWorker('probe', _probe)
        .withRouting(
          apiPrefix: '',
          api: (router) =>
              router.get('/sizing', (_) => sizingOf(App.make<Application>())),
        )
        .create();

void main() {
  test('the HTTP workers of a supervisor', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      sizedApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
      environment: const {'APP_ISOLATES': '2', 'DB_POOL_SIZE': '7'},
    );
    await supervisor.start();
    addTearDown(supervisor.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (var i = 0; i < 4; i++) {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/sizing'),
      );
      final response = await request.close();
      expect(
        await response.transform(const SystemEncoding().decoder).join(),
        '2 7',
      );
    }
  });

  test('the embedded workers', () async {
    final file = File(report);
    if (file.existsSync()) {
      file.deleteSync();
    }
    addTearDown(() {
      if (file.existsSync()) {
        file.deleteSync();
      }
    });
    final workers = EmbeddedWorkers(
      sizedApp,
      roles: const [],
      custom: const ['probe'],
      logger: Logger(minimumLevel: LogLevel.critical),
      environment: const {'APP_ISOLATES': '3', 'DB_POOL_SIZE': '6'},
    );
    await workers.start();
    addTearDown(workers.stop);
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!file.existsSync() || file.readAsStringSync().isEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the embedded worker wrote nothing');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(file.readAsStringSync(), '3 6');
  });

  test('on its own, an isolate would size itself as a command', () async {
    final app = sizedApp();
    await app.boot();
    addTearDown(app.shutdown);
    expect(sizingOf(app).split(' ').last, '10');
  });
}
