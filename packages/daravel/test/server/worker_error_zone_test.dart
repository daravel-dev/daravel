// An uncaught error from work a provider started at boot (a timer, a
// stream subscription) is reported once the application has booted, and
// the worker goes on serving; one during boot still fails the start, and a
// fatal error still ends the worker (#443).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/serve_guard.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

const _limit = Duration(seconds: 15);

/// Starts a periodic timer at boot, in the zone boot runs in. The timer
/// throws [pending] once a request has set it.
final class _BackgroundFault extends ServiceProvider {
  final logs = MemoryHandler();
  final fired = Completer<void>();
  Timer? timer;
  Object? pending;

  @override
  void boot(Container container) {
    container.make<Logger>().addHandler(logs);
    timer = Timer.periodic(const Duration(milliseconds: 20), (tick) {
      final error = pending;
      if (error == null) {
        return;
      }
      tick.cancel();
      // On the next turn: the request that armed the timer answers only
      // once the error has been dealt with.
      Timer.run(fired.complete);
      throw error;
    });
  }
}

/// Top-level factory: sendable to worker isolates.
Application backgroundFaultApp() {
  final fault = _BackgroundFault();
  return Application.configure(basePath: Directory.systemTemp.path)
      .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
      .withLogLevel(LogLevel.error)
      .withProviders([fault])
      .withShutdown((_) async => fault.timer?.cancel())
      .withRouting(
        apiPrefix: '',
        api: (router) {
          router.get('/whoami', (_) => {'isolate': Isolate.current.hashCode});
          router.get('/fault', (_) async {
            fault.pending = StateError('provider-timer-443');
            await fault.fired.future.timeout(_limit);
            final app = App.make<Application>();
            final lines = fault.logs.matching(
              LogLevel.error,
              'provider-timer-443',
            );
            return {
              'isolate': Isolate.current.hashCode,
              'uncaught': app.engine!.uncaughtErrors,
              'logged': lines.length,
              'stack': lines.isNotEmpty && lines.first.stackTrace != null,
            };
          });
          router.get('/provider-fatal', (request) {
            fault.pending = request.query['kind'] == 'oom'
                ? const OutOfMemoryError()
                : const StackOverflowError();
            return 'armed';
          });
        },
      )
      .create();
}

final class _UncaughtDuringBoot extends ServiceProvider {
  const _UncaughtDuringBoot();

  @override
  Future<void> boot(Container container) {
    Timer.run(() => throw StateError('uncaught-before-ready'));
    // Boot never completes: the error above is the only way out.
    return Completer<void>().future;
  }
}

Application uncaughtDuringBootApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([const _UncaughtDuringBoot()])
        .create();

final class _FailingBoot extends ServiceProvider {
  const _FailingBoot();

  @override
  Future<void> boot(Container container) async {
    await Future<void>.delayed(Duration.zero);
    throw StateError('boot-failed-443');
  }
}

Application failingBootApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withProviders([const _FailingBoot()])
        .create();

Supervisor _supervisor(ApplicationFactory factory, int port) => Supervisor(
  factory,
  ServeOptions(
    host: '127.0.0.1',
    port: port,
    isolates: 1,
    handleSignals: false,
    shutdownTimeout: const Duration(seconds: 5),
    readyTimeout: const Duration(seconds: 60),
  ),
  logger: Logger(minimumLevel: LogLevel.critical),
  // One worker that dies ends the supervisor.
  maxCrashesPerMinute: 1,
);

/// No kept-alive connection: a dead isolate's sockets may stay open until
/// the process ends, so a pooled one would hang.
Future<(int, String)> _get(int port, String path) async {
  final client = HttpClient();
  try {
    return await () async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port$path'),
      );
      request.persistentConnection = false;
      final response = await request.close();
      return (response.statusCode, await utf8.decodeStream(response));
    }().timeout(_limit);
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, Object?>> _json(int port, String path) async {
  final (status, body) = await _get(port, path);
  expect(status, 200, reason: body);
  return jsonDecode(body) as Map<String, Object?>;
}

/// The fault is reported once, with its stack trace, and the same isolate
/// answers before and after it.
Future<void> _survives(int port) async {
  final before = await _json(port, '/whoami');
  final fault = await _json(port, '/fault');
  expect(fault['isolate'], before['isolate']);
  expect(fault['uncaught'], 1);
  expect(fault['logged'], 1);
  expect(fault['stack'], isTrue);
  expect(await _json(port, '/whoami'), before);
}

Future<int> _boundPort(Application Function() app) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (DateTime.now().isBefore(deadline)) {
    final port = app().engine?.port;
    if (port != null) {
      return port;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('The application did not bind its HTTP server.');
}

void main() {
  test(
    'a worker isolate survives an error of a timer started at boot',
    () async {
      final port = await freePort();
      final supervisor = _supervisor(backgroundFaultApp, port);
      addTearDown(supervisor.stop);
      await supervisor.start();
      await _survives(port);
      expect(supervisor.stopping, isFalse);
      expect(supervisor.exitCode, 0);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('Application.serve guards the timers its boot started', () async {
    final app = backgroundFaultApp();
    final started = Completer<int>();
    final serving = app.serve(
      options: const ServeOptions(port: 0, handleSignals: false),
      onStarted: (engine) => started.complete(engine.port!),
    );
    addTearDown(() async {
      await app.shutdown();
      await serving.timeout(_limit);
    });
    await _survives(await started.future.timeout(_limit));
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('Application.serve guards what onStarted starts', () async {
    final app = backgroundFaultApp();
    final started = Completer<int>();
    final reported = Completer<void>();
    final serving = app.serve(
      options: const ServeOptions(port: 0, handleSignals: false),
      onStarted: (engine) {
        Timer.run(() {
          Timer.run(reported.complete);
          throw StateError('on-started-443');
        });
        started.complete(engine.port!);
      },
    );
    addTearDown(() async {
      await app.shutdown();
      await serving.timeout(_limit);
    });
    final port = await started.future.timeout(_limit);
    await reported.future.timeout(_limit);
    expect(app.engine!.uncaughtErrors, 1);
    expect((await _get(port, '/whoami')).$1, 200);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('serveWith guards the application it boots before serving', () async {
    Application? app;
    final serving = Application.serveWith(
      () => app = backgroundFaultApp(),
      host: '127.0.0.1',
      port: 0,
      isolates: 1,
      processes: 1,
    );
    addTearDown(() async {
      await app?.shutdown();
      await serving.timeout(_limit);
    });
    await _survives(await _boundPort(() => app!));
  }, timeout: const Timeout(Duration(minutes: 1)));

  group('a boot that fails reaches the caller', () {
    final failed = throwsA(
      isA<StateError>().having((e) => e.message, 'message', 'boot-failed-443'),
    );

    test('of Application.serve', () async {
      final app = failingBootApp();
      await expectLater(
        app
            .serve(options: const ServeOptions(port: 0, handleSignals: false))
            .timeout(_limit),
        failed,
      );
    });

    test('of Application.serveWith', () async {
      await expectLater(
        Application.serveWith(
          failingBootApp,
          host: '127.0.0.1',
          port: 0,
          isolates: 1,
          processes: 1,
        ).timeout(_limit),
        failed,
      );
    });
  });

  group('with no server running (a probe, or one that has stopped)', () {
    /// Throws [errors], one timer each, in [guard]'s zone, made (the zone
    /// is made on first use) inside a zone that collects what is handed on
    /// to it. One call per guard.
    Future<List<Object>> handedOn(ServeGuard guard, List<Object> errors) async {
      final seen = <Object>[];
      final done = Completer<void>();
      runZonedGuarded(() {
        guard.zone.run(() {
          for (final error in errors) {
            Timer.run(() => throw error);
          }
        });
        Timer(const Duration(milliseconds: 50), done.complete);
      }, (Object e, StackTrace _) => seen.add(e));
      await done.future;
      return seen;
    }

    test('an error is logged, not handed on', () async {
      final app = backgroundFaultApp();
      addTearDown(app.shutdown);
      await app.boot();
      final logs = MemoryHandler();
      app.logger.addHandler(logs);
      final guard = ServeGuard()..app = app;
      expect(await handedOn(guard, [StateError('probe-443')]), isEmpty);
      logs.assertLogged(LogLevel.error, 'Uncaught error in the application');
    });

    test('at most one line a second', () async {
      final app = backgroundFaultApp();
      addTearDown(app.shutdown);
      await app.boot();
      final logs = MemoryHandler();
      app.logger.addHandler(logs);
      final guard = ServeGuard()..app = app;
      expect(
        await handedOn(guard, [for (var i = 0; i < 3; i++) StateError('$i')]),
        isEmpty,
      );
      expect(logs.matching(LogLevel.error, 'Uncaught error'), hasLength(1));
    });

    for (final error in [
      const OutOfMemoryError(),
      const StackOverflowError(),
    ]) {
      test('a fatal ${error.runtimeType} is still handed on', () async {
        final app = backgroundFaultApp();
        addTearDown(app.shutdown);
        await app.boot();
        final guard = ServeGuard()..app = app;
        expect(await handedOn(guard, [error]), [same(error)]);
      });
    }
  });

  test('an uncaught error during boot still fails the start', () async {
    final port = await freePort();
    final supervisor = _supervisor(uncaughtDuringBootApp, port);
    addTearDown(supervisor.stop);
    await expectLater(
      supervisor.start().timeout(const Duration(seconds: 50)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'Worker 0 exited before it was ready.',
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final kind in ['oom', 'stack']) {
    test('a fatal error ($kind) of a timer started at boot still ends the '
        'worker', () async {
      final port = await freePort();
      final supervisor = _supervisor(backgroundFaultApp, port);
      addTearDown(supervisor.stop);
      await supervisor.start();
      try {
        await _get(port, '/provider-fatal?kind=$kind');
      } on OSError {
        // No IOException: macOS says so of a connection that was reset.
      } on IOException {
        // The worker can die before its answer is written.
      } on TimeoutException {
        // A dead isolate's socket can stay open.
      }
      await supervisor.done.timeout(_limit);
      expect(supervisor.exitCode, 1);
    }, timeout: const Timeout(Duration(minutes: 1)));
  }
}
