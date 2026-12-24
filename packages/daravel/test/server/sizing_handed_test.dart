// Blueprint #177: the isolates of a server are handed the numbers that
// APP_ISOLATES=auto and DB_POOL_SIZE=auto stand for, rather than sizing
// them again (where a worker would not know its server's pool was sized).
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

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
          api: (router) => router
            ..get('/sizing', (_) => sizingOf(App.make<Application>()))
            ..get(
              '/both',
              (_) =>
                  '${Isolate.current.hashCode}|'
                  '${sizingOf(App.make<Application>())}',
            )
            ..get('/restart', (_) {
              final app = App.make<Application>();
              Timer(const Duration(milliseconds: 50), () {
                unawaited(app.restart());
              });
              return 'restarting';
            }),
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
      // The number of the server's options wins over the one handed.
      environment: const {'APP_ISOLATES': '3', 'DB_POOL_SIZE': '7'},
    );
    await supervisor.start();
    addTearDown(supervisor.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<String?> get(String path) async {
      try {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        // A new connection each time: the kernel hands each to a worker,
        // a kept one stays with the worker that took it.
        request.persistentConnection = false;
        final response = await request.close();
        if (response.statusCode != 200) {
          await response.drain<void>();
          return null;
        }
        return await response.transform(const SystemEncoding().decoder).join();
      } on OSError {
        // No IOException: macOS says so of a connection that was reset.
        return null;
      } on IOException {
        return null;
      }
    }

    // Both workers, each with the numbers.
    final workers = <String>{};
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (workers.length < 2) {
      final answer = await get('/both');
      if (answer != null) {
        final [who, sizing] = answer.split('|');
        expect(sizing, '2 7');
        workers.add(who);
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('two workers did not answer: $workers');
      }
    }
    // One started again is handed the same numbers.
    expect(await get('/restart'), 'restarting');
    while (true) {
      final answer = await get('/both');
      if (answer != null) {
        final [who, sizing] = answer.split('|');
        expect(sizing, '2 7');
        if (!workers.contains(who)) {
          break;
        }
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('no worker was started again');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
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
