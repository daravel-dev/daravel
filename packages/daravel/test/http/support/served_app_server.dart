import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// An application served as a project serves it, by
/// `Application.serveWith` from `main`, for served_application_test.dart.
///
///     served_app_server <port> [<isolates> | env]
///
/// Its directory is the environment's `SERVED_DIRECTORY`. It logs as JSON
/// lines on its output and answers `/metrics`. `GET /__stop` shuts the
/// application down: with one isolate the process then ends, with code 0.

/// The application of this isolate, for the route that shuts it down.
Application? _served;

String get _isolate => Isolate.current.debugName ?? 'main';

Stream<List<int>> _chunks(int count, int size) async* {
  final chunk = Uint8List(size)..fillRange(0, size, 0x78);
  for (var i = 0; i < count; i++) {
    yield chunk;
  }
}

/// Top level and without parameters: a worker isolate calls it too.
Application createApp() {
  final directory = Platform.environment['SERVED_DIRECTORY']!;
  final app = Application.configure(basePath: directory)
      .withEnv({
        'APP_ENV': Platform.environment['SERVED_ENV'] ?? 'production',
        'APP_DEBUG': 'false',
        'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
        // SERVED_DB_CONNECTION=pgsql: configured, never connected to.
        'DB_CONNECTION':
            Platform.environment['SERVED_DB_CONNECTION'] ?? 'sqlite',
        'DB_DATABASE': '$directory${Platform.pathSeparator}db.sqlite',
        'LOG_CHANNEL': 'json',
        'METRICS_ENABLED': 'true',
        // With the workers of `Concurrency` (1 to 4): 10 to 13 isolates
        // that can be busy for one HTTP isolate, 21 to 27 for two. The VM
        // runs 16 at a time. SERVED_HASH_CONCURRENCY=0 asks for the
        // default.
        'HASH_CONCURRENCY':
            Platform.environment['SERVED_HASH_CONCURRENCY'] ?? '8',
        if (Platform.environment['SERVED_EMBED_SCHEDULER'] == 'true')
          'SERVER_EMBED_SCHEDULER': 'true',
        // With SERVED_NO_EMBED_WORKERS, main passes `embedWorkers: []`, as
        // `reverb:start` does: none of these runs.
        if (Platform.environment['SERVED_NO_EMBED_WORKERS'] == 'true')
          'SERVER_EMBED_WORKERS': 'horizon,ticker',
        if (Platform.environment['SERVED_EMBED_PROBE'] == 'true')
          'SERVER_EMBED_WORKERS': 'probe',
        // Wins over what a parent of APP_PROCESSES puts in the environment
        // of its children.
        // SERVED_CHILD_CONFLICT: a child of APP_PROCESSES is given other
        // numbers of its own, which what its parent hands must win over.
        // SERVED_WORKER_CONFLICT: an HTTP worker isolate and the embedded
        // probe are given a pool of their own, which what their server
        // hands must win over.
        if (Platform.environment['SERVED_WORKER_CONFLICT'] == 'true' &&
            (_isolate.startsWith('daravel-worker-') ||
                _isolate == 'daravel-probe'))
          'DB_POOL_SIZE': '1',
        if (_conflict) ...{
          'APP_ISOLATES': '1',
          'SERVER_EMBED_SCHEDULER': 'false',
          'SERVER_EMBED_WORKERS': '',
          'DB_POOL_SIZE': '1',
        },
        if (Platform.environment['SERVED_EMPTY_POOL'] == 'true') ...{
          'DB_POOL_SIZE': '',
          // Nor can withEnv hide what the parent hands.
          'DARAVEL_PROCESS_OVERRIDES': '',
        },
      })
      // A store of one isolate that only the booted application shows
      // (CACHE_STORE=local in the environment).
      .withCacheStore('local', (c) => MemoryStore())
      // A default connection of SQLite in memory that only the booted
      // application shows (DB_CONNECTION=tenant in the environment).
      .withDatabaseConnection(
        'tenant',
        (env) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      )
      .withProviders(const [_BootLine()])
      // Logs APP_ISOLATES and the pool of the default connection of its
      // application.
      .withEmbeddedWorker('probe', (app, control) async {
        final db = app.config.section<DatabaseConfig>();
        app.logger.info(
          'embedded sizing ${app.env.maybeString('APP_ISOLATES')} '
          '${db.connections[db.defaultConnection]!.options['pool']}',
        );
        await control.stopping;
        return 0;
      })
      .withRouting(
        apiPrefix: '',
        api: (router) => router
          ..get('/ok', (_) => 'ok $_isolate')
          // APP_ISOLATES and the pool of the default connection here.
          // What this process runs, and which process it is.
          ..get('/topology', (_) {
            final db = _served!.config.section<DatabaseConfig>();
            final env = _served!.env;
            return '${env.maybeString('APP_ISOLATES')} '
                '${db.connections[db.defaultConnection]!.options['pool']} '
                '${env.maybeString('SERVER_EMBED_SCHEDULER')} '
                '${env.maybeString('SERVER_EMBED_WORKERS')}|$pid|$_isolate';
          })
          ..get('/exit-process', (_) {
            Timer(const Duration(milliseconds: 50), () => exit(3));
            return 'exiting';
          })
          ..get('/sizing', (_) {
            final db = _served!.config.section<DatabaseConfig>();
            return '${_served!.env.maybeString('APP_ISOLATES')} '
                '${db.connections[db.defaultConnection]!.options['pool']} '
                '$_isolate';
          })
          // The hashing isolates of this isolate's pool, and the HTTP
          // isolates it counted them for.
          ..get(
            '/hashing',
            (_) =>
                '${Hash.manager.config.effectiveConcurrency} '
                '${Hash.manager.config.serverIsolates} '
                '${Hash.manager.config.embeddedIsolates} $_isolate',
          )
          // 1024 bytes of the 4096 it declares.
          ..get(
            '/short',
            (_) => Response.stream(
              _chunks(1, 1024),
              contentType: 'application/octet-stream',
              contentLength: 4096,
            ),
          )
          // A future nothing awaits fails after the answer.
          ..get('/fails-later', (_) {
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 20),
                () => throw StateError('later'),
              ),
            );
            return 'ok';
          })
          // Hands the server's own zone an error nothing catches, of a
          // `kind`.
          ..get('/__inject', (request) {
            final Object error = switch (request.query['kind']) {
              'stack-overflow' => const StackOverflowError(),
              'exception' => const FormatException('handed to the server'),
              _ => StateError('handed to the server'),
            };
            _served!.engine!.zone.run(() {
              Future<void>.error(error);
            });
            return 'handed $_isolate';
          })
          ..get('/__stop', (_) {
            Timer(
              const Duration(milliseconds: 50),
              () => unawaited(_served?.shutdown()),
            );
            return 'stopping';
          }),
      )
      .create();
  _served = app;
  return app;
}

/// Says on the output, as a log record, each boot of the main isolate's
/// application: a server boots it once.
final class _BootLine extends ServiceProvider {
  const _BootLine();

  @override
  void boot(Container container) {
    if (_isolate == 'main') {
      stdout.writeln('{"message":"provider booted in main"}');
    }
  }
}

/// A child of APP_PROCESSES with SERVED_CHILD_CONFLICT.
final bool _conflict =
    Platform.environment['SERVED_CHILD_CONFLICT'] == 'true' &&
    Platform.environment.containsKey('DARAVEL_PROCESS_INDEX');

Future<void> main(List<String> arguments) async {
  exitCode = await Application.serveWith(
    createApp,
    host: '127.0.0.1',
    port: int.parse(arguments[0]),
    // `env`: none given, APP_ISOLATES of the environment counts.
    // A child of SERVED_CHILD_CONFLICT is given arguments of its own too.
    isolates: _conflict
        ? 1
        : switch (arguments.elementAtOrNull(1)) {
            null => 1,
            'env' => null,
            final isolates => int.parse(isolates),
          },
    embedScheduler: _conflict ? false : null,
    embedWorkers: Platform.environment['SERVED_NO_EMBED_WORKERS'] == 'true'
        ? const []
        : null,
    // SERVED_PROCESSES: as `serve --processes`; the children serve on the
    // port and the ones after it.
    processes: int.tryParse(Platform.environment['SERVED_PROCESSES'] ?? ''),
    // The test runs this compiled to a .dill, which selfArguments does
    // not repeat as it repeats a .dart script.
    childArguments: [
      if (Platform.script.path.endsWith('.dill')) Platform.script.toFilePath(),
      ...arguments,
    ],
  );
}
