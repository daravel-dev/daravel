// The probe of the memory watch is Daravel's own; its tests set it too.
// ignore_for_file: invalid_use_of_internal_member

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:io' as io show HttpException;
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/exit_backstop.dart';
import 'package:daravel/src/server/memory_watch.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:test/test.dart';

import '../../daravel/test/server/support/free_port.dart';
import '../../daravel/test/server/support/memory_probe.dart';
import 'support/backend.dart';

/// One directory per test process, which the worker isolates find again:
/// they are given nothing but a top-level factory.
final Directory _base = Directory(
  '${Directory.systemTemp.path}${Platform.pathSeparator}daravel_native_$pid',
);

Application _app(Map<String, String> settings) =>
    Application.configure(basePath: _base.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DARAVEL_ENGINE': 'native',
          'HTTP_NATIVE_BACKEND': testBackend,
          'DB_CONNECTION': 'sqlite',
          'DB_DATABASE': '${_base.path}${Platform.pathSeparator}db.sqlite',
          'CACHE_STORE': 'database',
          'SHUTDOWN_TIMEOUT': '10s',
          ...settings,
        })
        .withHealthChecks(const [], defaults: false)
        .withLogLevel(LogLevel.critical)
        .withMiddleware(
          (m) => m.use([
            FunctionalMiddleware(
              (request, next) async => (await next(request))
                  .withHeader('x-isolate', '${Isolate.current.debugName}')
                  .withHeader(
                    'x-engine',
                    '${App.make<Application>().engine?.engineName}',
                  ),
            ),
          ]),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            // Writes, then outlives its timeout in a transaction.
            router
                .post(
                  '/late',
                  (request) => DB.transaction(() async {
                    await DB.table('orders').insert({
                      'item': await request.input<String>('item'),
                      'isolate': 'late',
                    });
                    await request.cancellation.whenCancelled;
                    await DB.table('orders').count();
                    return 'never';
                  }),
                )
                .timeout(const Duration(milliseconds: 300));
            router.post('/orders', (request) async {
              // Long enough for every other request to arrive meanwhile.
              await Future<void>.delayed(const Duration(milliseconds: 300));
              final id = await DB.table('orders').insertGetId({
                'item': await request.input<String>('item'),
                'isolate': Isolate.current.debugName,
              });
              return Response.created({'order': id});
            }).idempotent();
            router.get('/orders', (_) => DB.table('orders').count());
            router.get('/slow', (_) async {
              await Future<void>.delayed(const Duration(milliseconds: 900));
              return 'done';
            });
          },
        )
        .create();

Application _plain() => _app(const {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'});

/// What came with 1.31 and is not the engine's own, checked where an
/// application sees it: through a socket of the native engine (#762). The
/// swap by `SIGHUP` has a file of its own.
void main() {
  if (backendUnavailable() case final reason?) {
    test('native lifecycle', () {}, skip: 'Not on this machine: $reason');
    return;
  }

  setUp(() async {
    _base.createSync(recursive: true);
    addTearDown(() async {
      try {
        await _base.delete(recursive: true);
      } on FileSystemException {
        // Windows may still hold the database; it is a temporary file.
      }
    });
    final app = _plain();
    await app.boot();
    final schema = SchemaBuilder(
      await app.container.make<DatabaseManager>().executor(),
    );
    await const CreateCacheTable().up(schema);
    await schema.create('orders', (table) {
      table.id();
      table.string('item');
      table.string('isolate');
    });
    await app.shutdown();
  });

  Future<(int, String, HttpHeaders)> send(
    int port,
    String path, {
    Object? json,
    Map<String, String> headers = const {},
  }) async {
    // A connection each: the engine spreads them over the isolates.
    final client = HttpClient();
    try {
      final request = await client.open(
        json == null ? 'GET' : 'POST',
        '127.0.0.1',
        port,
        path,
      );
      headers.forEach(request.headers.set);
      if (json != null) {
        final body = utf8.encode(jsonEncode(json));
        // A declared length: chunked bodies are refused by default.
        request
          ..headers.contentType = ContentType.json
          ..contentLength = body.length
          ..add(body);
      }
      final response = await request.close();
      return (
        response.statusCode,
        await utf8.decodeStream(response),
        response.headers,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> until(String what, FutureOr<bool> Function() condition) async {
    final watch = Stopwatch()..start();
    while (!await condition()) {
      if (watch.elapsed > const Duration(seconds: 60)) {
        fail('$what did not happen');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// A supervisor of [isolates] workers on the native engine.
  Future<int> supervise(int isolates) async {
    final port = await freePort();
    final supervisor = Supervisor(
      _plain,
      ServeOptions(
        host: '127.0.0.1',
        port: port,
        isolates: isolates,
        handleSignals: false,
        engine: 'native',
        shutdownTimeout: const Duration(seconds: 5),
      ),
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await supervisor.start();
    addTearDown(supervisor.stop);
    return port;
  }

  test('HTTP_CANCEL_ON_TIMEOUT=enforce: 503, and the transaction of the '
      'request rolls back', () async {
    final port = await supervise(1);
    final watch = Stopwatch()..start();
    final (status, _, headers) = await send(
      port,
      '/late',
      json: {'item': 'tea'},
    );
    expect(status, 503);
    expect(headers.value('x-engine'), 'native');
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    // The connection of the pool came back too: this query needs it.
    expect((await send(port, '/orders')).$2, '0');
  });

  test('an idempotent route: 50 identical posts to 4 isolates at once make '
      'one row, and a repeat gets the stored answer', () async {
    final port = await supervise(4);
    Future<(int, String, HttpHeaders)> post() => send(
      port,
      '/orders',
      json: {'item': 'tea'},
      headers: {'idempotency-key': '"order-1"'},
    );
    bool replayed(HttpHeaders headers) =>
        headers.value('idempotency-replayed') == 'true';

    final answers = await Future.wait([for (var i = 0; i < 50; i++) post()]);
    expect([for (final a in answers) a.$1], everyElement(anyOf(201, 409)));
    expect(answers.where((a) => a.$1 == 201 && !replayed(a.$3)), hasLength(1));
    expect(
      {for (final a in answers) a.$3.value('x-isolate')}.length,
      greaterThan(1),
    );
    expect({for (final a in answers) a.$3.value('x-engine')}, {'native'});
    for (var i = 0; i < 5; i++) {
      final (status, body, headers) = await post();
      expect((status, body, replayed(headers)), (201, '{"order":1}', true));
    }
    expect((await send(port, '/orders')).$2, '1');
  }, timeout: const Timeout(Duration(seconds: 100)));

  for (final isolates in [1, 2]) {
    test('the memory watch with $isolates isolate(s): readiness fails from '
        'the warning on, the restart drains and returns 12, and the request '
        'in flight is answered', () async {
      final memory = FakeMemory(every: const Duration(milliseconds: 50))
        ..install();
      addTearDown(() => MemoryProbe.current = const MemoryProbe());
      // The server stops for its memory in the process of the tests.
      ExitBackstop.enabled = false;
      final port = await freePort();
      final code = Application.serveWith(
        _watched,
        host: '127.0.0.1',
        port: port,
        isolates: isolates,
      );
      await until('the start', () async {
        try {
          return (await send(port, '/up')).$1 == 200;
        } on SocketException {
          return false;
        } on io.HttpException {
          // The library listens a moment before an isolate takes its
          // connections, and closes one that comes in between ("The start"
          // in the guide's list of differences).
          return false;
        }
      });
      expect((await send(port, '/orders')).$3.value('x-engine'), 'native');
      memory.percent = 85;
      await until(
        'readiness failing',
        () async => (await send(port, '/up/ready')).$1 == 503,
      );
      memory.percent = 10;
      expect((await send(port, '/up')).$1, 200);
      await until(
        'readiness passing',
        () async => (await send(port, '/up/ready')).$1 == 200,
      );
      final slow = send(port, '/slow');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      memory.percent = 95;
      final (status, body, _) = await slow;
      expect((status, body), (200, 'done'));
      expect(await code, MemoryThresholds.exitCode);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}

Application _watched() => _app(const {
  'SERVER_MEMORY_RESTART_PERCENT': '90',
  'SERVER_MEMORY_FAIL_READINESS': 'true',
});
