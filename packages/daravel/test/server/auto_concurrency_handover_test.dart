import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

int _running = 0;

/// Top-level factory: sendable to worker isolates. `/together` answers how
/// many of its handlers ran at once in this isolate when it started.
Application togetherApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.error)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/together', (_) async {
              final together = ++_running;
              await Future<void>.delayed(const Duration(milliseconds: 20));
              _running--;
              return '$together';
            });
          },
        )
        .create();

/// `HTTP_MAX_CONCURRENCY=auto` reaches the engine that serves, whoever
/// starts it.
void main() {
  test('the workers of a supervisor set their own limit', () async {
    final port = await freePort();
    final supervisor = Supervisor(
      togetherApp,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: 2,
        handleSignals: false,
        shutdownTimeout: const Duration(seconds: 5),
        readyTimeout: const Duration(seconds: 60),
        // Bounds no other setting has, to tell this one by.
        concurrency: const HandlerConcurrency.auto(min: 1, max: 1),
      ),
      logger: Logger(minimumLevel: LogLevel.error),
    );
    await supervisor.start().timeout(const Duration(seconds: 75));
    addTearDown(supervisor.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final answers = await Future.wait([
      for (var n = 0; n < 24; n++)
        () async {
          final request = await client.getUrl(
            Uri.parse('http://127.0.0.1:$port/together'),
          );
          return utf8.decodeStream(await request.close());
        }(),
    ]);
    expect(answers, everyElement('1'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('Application.serveWith', () {
    Future<int?> limitOf({
      HandlerConcurrency? concurrency,
      Map<String, String> env = const {},
    }) async {
      late Application app;
      final started = Completer<void>();
      final served = Application.serveWith(
        () => app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:', ...env})
            .withLogLevel(LogLevel.critical)
            .create(),
        host: '127.0.0.1',
        port: 0,
        concurrency: concurrency,
      );
      unawaited(
        served.whenComplete(() {
          if (!started.isCompleted) {
            started.complete();
          }
        }),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!started.isCompleted) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        if (app.engine?.port != null) {
          break;
        }
        if (DateTime.now().isAfter(deadline)) {
          fail('the server did not start');
        }
      }
      final limit = app.engine?.handlerLimit;
      await app.shutdown();
      await served;
      return limit;
    }

    test('hands it to the engine of this process', () async {
      expect(
        await limitOf(concurrency: const HandlerConcurrency.auto(max: 9)),
        9,
      );
    });

    test('reads it from the environment', () async {
      expect(await limitOf(env: {'HTTP_MAX_CONCURRENCY': 'auto:2-7'}), 7);
    });

    test('lets the worker set it when nothing does, and 0 turns it '
        'off', () async {
      expect(await limitOf(), 65536);
      expect(await limitOf(env: {'HTTP_MAX_CONCURRENCY': '0'}), isNull);
      expect(
        await limitOf(concurrency: const HandlerConcurrency.off()),
        isNull,
      );
    });
  });

  test('with several processes the option wins over a value of the '
      'environment that cannot be read', () async {
    // The supervisor of APP_PROCESSES starts after the options were read:
    // the shutdown of the probe, just before, is where this test stops it.
    Future<Object?> outcome({
      HandlerConcurrency? concurrency,
      int? maxConcurrency,
    }) async {
      try {
        return await Application.serveWith(
          () => Application.configure(basePath: Directory.systemTemp.path)
              .withEnv(const {
                'APP_KEY':
                    'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
                'APP_ENV': 'testing',
                'DB_DATABASE': ':memory:',
                'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
                'HTTP_MAX_CONCURRENCY': 'auto:9-8',
              })
              .withLogLevel(LogLevel.critical)
              .withShutdown((_) async => throw const _BeforeSpawn())
              .create(),
          host: '127.0.0.1',
          port: await freePort(),
          processes: 2,
          concurrency: concurrency,
          maxConcurrency: maxConcurrency,
        );
      } on Object catch (error) {
        return error;
      }
    }

    expect(await outcome(), isA<ArgumentError>());
    expect(
      await outcome(concurrency: const HandlerConcurrency.off()),
      isA<_BeforeSpawn>(),
    );
    expect(await outcome(maxConcurrency: 8), isA<_BeforeSpawn>());
  });

  test('every process of APP_PROCESSES is given it', () {
    final source = File('lib/src/foundation/application.dart')
        .readAsStringSync();
    expect(
      source,
      contains(
        "if (concurrency != null) 'HTTP_MAX_CONCURRENCY': '\$concurrency',",
      ),
    );
  });
}

final class _BeforeSpawn implements Exception {
  const _BeforeSpawn();
}
