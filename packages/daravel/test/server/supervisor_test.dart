import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Top-level factory: sendable to worker isolates (BLUEPRINT_V2 §5.2).
Application
supervisedApp() => Application.configure(basePath: Directory.systemTemp.path)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'METRICS_ENABLED': 'true',
      // Named by the environment, run by no supervisor here: the workers
      // are told what the supervisor's options run instead.
      'SERVER_EMBED_WORKERS': 'horizon',
    })
    .withLogLevel(LogLevel.warning)
    .withRouting(
      apiPrefix: '',
      api: (router) {
        router.get('/whoami', (_) => {'isolate': Isolate.current.debugName});
        router.get(
          '/hashing',
          (_) => {
            'isolates': Hash.manager.config.serverIsolates,
            'embedded': Hash.manager.config.embeddedIsolates,
          },
        );
        router.get('/limited', (_) => 'ok').middleware(const ['throttle:3,1']);
        router.get(
          '/hits',
          (_) async => {'hits': await Cache.store('process').increment('hits')},
        );
        router.get('/boom', (_) => throw StateError('boom'));
        router.get(
          '/scope',
          (req) => {'same': identical(AuthScope.request(), req)},
        );
      },
    )
    .create();

void main() {
  supervisorRobustnessTests();
  test(
    'supervisor runs 2 workers on one port with process-scope state',
    () async {
      final port = await freePort();
      // This test once hit its 2-minute timeout in a full run and did not
      // again in 45 runs. Each step has a named timeout so the next one
      // says which step it was, and whether the port still took
      // connections then (another test file reusing it is a suspect).
      Future<String> portState() async {
        try {
          final socket = await Socket.connect(
            '127.0.0.1',
            port,
            timeout: const Duration(seconds: 1),
          );
          socket.destroy();
          return 'still accepts connections';
        } on Object catch (error) {
          return 'refuses connections ($error)';
        }
      }

      Future<T> step<T>(
        String name,
        Duration limit,
        Future<T> Function() body,
      ) => body().timeout(
        limit,
        onTimeout: () async => throw TimeoutException(
          'step "$name" took over $limit; port $port ${await portState()}',
        ),
      );
      final supervisor = Supervisor(
        supervisedApp,
        ServeOptions(
          host: '127.0.0.1',
          port: port,
          isolates: 2,
          // Started by serveWith, not by the supervisor: here only what
          // the workers are told the process runs.
          embedScheduler: true,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 5),
          readyTimeout: const Duration(seconds: 60),
        ),
        logger: Logger(minimumLevel: .warning),
      );
      // Past its own readyTimeout (60 s), so that error shows first.
      await step('start', const Duration(seconds: 75), supervisor.start);
      addTearDown(supervisor.stop);
      expect(supervisor.ports, [port, port]);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<(int, String)> get(String path) =>
          step('GET $path', const Duration(seconds: 30), () async {
            final request = await client.getUrl(
              Uri.parse('http://127.0.0.1:$port$path'),
            );
            final response = await request.close();
            return (response.statusCode, await utf8.decodeStream(response));
          });

      final isolates = <String>{};
      for (var i = 0; i < 40; i++) {
        final (status, body) = await get('/whoami');
        expect(status, 200);
        isolates.add(
          (jsonDecode(body) as Map<String, Object?>)['isolate'] as String,
        );
      }
      expect(isolates, isNotEmpty);
      expect(isolates.every((n) => n.startsWith('daravel-worker-')), isTrue);

      // The environment of every worker says what the server runs, though
      // the application's own says nothing of it: the default of
      // HASH_CONCURRENCY counts it.
      for (var i = 0; i < 4; i++) {
        expect(jsonDecode((await get('/hashing')).$2), {
          'isolates': 2,
          'embedded': 1,
        });
      }

      // Rate limit is process-wide: exactly 3 succeed no matter which
      // worker answered.
      final statuses = <int>[];
      for (var i = 0; i < 5; i++) {
        statuses.add((await get('/limited')).$1);
      }
      expect(statuses, [200, 200, 200, 429, 429]);

      // Process cache is shared.
      var last = 0;
      for (var i = 0; i < 10; i++) {
        final (_, body) = await get('/hits');
        last = (jsonDecode(body) as Map<String, Object?>)['hits'] as int;
      }
      expect(last, 10);

      // The request is bound in its scope (guards rely on it).
      expect(jsonDecode((await get('/scope')).$2), {'same': true});

      // Metrics are merged across workers by the coordinator. The answering
      // worker publishes its own snapshot fresh; the other one publishes on
      // its next tick (every second) once a publish still waiting for its
      // answer is done, which a loaded machine can push past any fixed
      // wait. So the merged view is asked again until it holds both, within
      // a bound far past a few ticks.
      const whoami =
          'http_requests_total{method="GET",route="/whoami",status="200"} 40';
      var metrics = '';
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline)) {
        metrics = (await get('/metrics')).$2;
        if (metrics.contains(whoami)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      expect(metrics, contains(whoami));
      expect(
        RegExp(
          '^process_resident_memory_bytes ',
          multiLine: true,
        ).allMatches(metrics),
        hasLength(1),
      );

      // Handler errors are rendered, never kill a worker.
      expect((await get('/boom')).$1, 500);
      expect((await get('/whoami')).$1, 200);

      await step('stop', const Duration(seconds: 20), supervisor.stop);
      expect(supervisor.exitCode, 0);
      // Nothing listens any more: the connection is refused, or a socket
      // the OS still had open is closed or reset before any header (under
      // load: `Connection reset by peer`, CI 2026-12-21).
      // (`dart:io`'s HttpException is shadowed by Daravel's here.)
      await expectLater(
        get('/whoami'),
        throwsA(
          predicate<Object>(
            (e) =>
                e is SocketException ||
                '$e'.contains('Connection closed') ||
                '$e'.contains('Connection reset by peer'),
            'a refused or closed connection',
          ),
        ),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

/// A provider whose boot never finishes: the worker never binds, never
/// sends WorkerReady.
final class _NeverBoots extends ServiceProvider {
  @override
  Future<void> boot(Container container) => Completer<void>().future;
}

/// Top-level factory: sendable to worker isolates.
Application neverReadyApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.warning)
        .withProviders([_NeverBoots()])
        .create();

/// Boots in the main isolate, never in a worker.
final class _NeverBootsInWorker extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    if (container.make<Application>().supervised) {
      await Completer<void>().future;
    }
  }
}

/// A file database: serveWith refuses an in-memory one with several
/// isolates.
Application slowWorkerApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${Directory.systemTemp.path}/daravel_slow_$pid.db',
          'SERVER_READY_TIMEOUT': '1500ms',
        })
        .withLogLevel(LogLevel.critical)
        .withProviders([_NeverBootsInWorker()])
        .create();

void supervisorRobustnessTests() {
  test('SERVER_READY_TIMEOUT bounds the wait for the workers of a '
      'server', () async {
    final watch = Stopwatch()..start();
    await expectLater(
      Application.serveWith(
        slowWorkerApp,
        host: '127.0.0.1',
        port: await freePort(),
        isolates: 2,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('within 1.5s. Set SERVER_READY_TIMEOUT'),
        ),
      ),
    );
    // Not the 30 seconds it is without the setting.
    expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
  });

  test(
    'a worker that never becomes ready is killed, not left behind',
    () async {
      final supervisor = Supervisor(
        neverReadyApp,
        ServeOptions(
          host: '127.0.0.1',
          port: await freePort(),
          isolates: 1,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 10),
          readyTimeout: const Duration(milliseconds: 500),
        ),
        logger: Logger(minimumLevel: .error),
      );
      await expectLater(
        supervisor.start(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            // It names the setting of its timeout.
            'Worker 0 did not become ready within 0.5s. Set '
                'SERVER_READY_TIMEOUT to a longer time when its boot needs '
                'it.',
          ),
        ),
      );
      // The isolate was killed and forgotten, so stop() has nothing to
      // drain and returns now; a zombie would have held it until the
      // shutdown deadline (12 s).
      final watch = Stopwatch()..start();
      await supervisor.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(supervisor.exitCode, 0);
    },
  );
}
