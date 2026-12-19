import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What `/metrics` shows of `HTTP_MAX_CONCURRENCY`: the limit a worker
/// applies (`http_handler_limit`) and the requests that wait for a turn
/// (`http_requests_waiting`).
void main() {
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late AppMetrics metrics;
  late Map<String, Completer<void>> holds;
  late List<String> started;

  Future<HttpClientResponse> get(String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    return request.close();
  }

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// The value of the one series of [name], or null without one.
  double? series(String name) {
    final line = RegExp(
      '^$name\\{worker="[^"]+"\\} (\\S+)\$',
      multiLine: true,
    ).allMatches(metrics.registry.render()).toList();
    expect(line.length, lessThan(2), reason: 'one series a worker');
    return line.isEmpty ? null : double.parse(line.single.group(1)!);
  }

  Future<void> serve(ServeOptions options) async {
    engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      onHandlerLimit: metrics.recordHandlerLimit,
      onWaiting: metrics.recordWaiting,
    );
    await engine.start();
    addTearDown(() {
      for (final hold in holds.values) {
        if (!hold.isCompleted) {
          hold.complete();
        }
      }
      return engine.stop();
    });
  }

  Future<List<Future<HttpClientResponse>>> hold(int count) async {
    final answers = <Future<HttpClientResponse>>[];
    for (var n = 0; n < count; n++) {
      final before = engine.inFlight;
      answers.add(get('/hold/r$n'));
      await waitFor(() => engine.inFlight == before + 1);
    }
    return answers;
  }

  Future<void> finish(List<Future<HttpClientResponse>> answers) async {
    final all = Future.wait(answers);
    var answered = false;
    unawaited(all.whenComplete(() => answered = true));
    while (!answered) {
      for (final hold in holds.values) {
        if (!hold.isCompleted) {
          hold.complete();
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    for (final answer in await all) {
      expect(answer.statusCode, 200);
      await answer.drain<void>();
    }
  }

  setUp(() async {
    holds = <String, Completer<void>>{};
    started = <String>[];
    final pool = _Pool(4);
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/hold/{name}', (request) async {
              final name = request.routeParams['name']!;
              started.add(name);
              await (holds[name] = Completer<void>()).future;
              return name;
            });
            router.get('/work', (_) async {
              for (var n = 0; n < 20; n++) {
                await pool.use(() => Future<void>(() {}));
              }
              return 'work';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    metrics = app.container.make<AppMetrics>();
    client = HttpClient()..maxConnectionsPerHost = 64;
    addTearDown(() => client.close(force: true));
  });

  test('a fixed limit is shown, and the requests that wait for a turn are '
      'counted while they wait', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 2,
      ),
    );
    expect(series('http_handler_limit'), 2);
    expect(series('http_requests_waiting'), 0);

    final answers = await hold(5);
    await waitFor(() => engine.waitingRequests == 3);
    expect(series('http_requests_waiting'), 3);
    expect(series('http_handler_limit'), 2);

    await finish(answers);
    expect(engine.waitingRequests, 0);
    expect(series('http_requests_waiting'), 0);
    expect(series('http_handler_limit'), 2);
  });

  /// Serves with `auto` until a load of quick handlers on a pool of four
  /// has brought the limit to six, and leaves it there.
  Future<void> closeLimit() async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.auto(),
      ),
    );
    expect(series('http_handler_limit'), 65536);
    var busy = true;
    final load = Future.wait([
      for (var n = 0; n < 24; n++)
        () async {
          while (busy) {
            await (await get('/work')).drain<void>();
          }
        }(),
    ]);
    await waitFor(() => engine.handlerLimit == 6 && engine.waitingRequests > 0);
    expect(series('http_handler_limit'), 6);
    expect(series('http_requests_waiting'), engine.waitingRequests);
    busy = false;
    await load;
    expect(series('http_requests_waiting'), 0);
    expect(series('http_handler_limit'), engine.handlerLimit);
  }

  test('with auto the limit shown follows the worker, also when it has '
      'nothing to do', () async {
    await closeLimit();
    await waitFor(() => !engine.lagTimerActive);
    expect(series('http_handler_limit'), 65536);
  });

  test('a stop, which lets everyone in, shows that', () async {
    await closeLimit();
    await engine.stop();
    expect(series('http_handler_limit'), 65536);
  });

  test('with auto the requests that wait are counted too', () async {
    // Bounds that leave the limit nowhere to go, so that the line stays.
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        concurrency: HandlerConcurrency.auto(min: 2, max: 2),
      ),
    );
    expect(series('http_handler_limit'), 2);

    final answers = await hold(5);
    await waitFor(() => engine.waitingRequests == 3);
    expect(series('http_requests_waiting'), 3);

    await finish(answers);
    expect(series('http_requests_waiting'), 0);
    expect(series('http_handler_limit'), 2);
  });

  test('a worker without a limit shows neither', () async {
    await serve(
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
    );
    final answers = await hold(3);
    expect(series('http_handler_limit'), isNull);
    expect(series('http_requests_waiting'), isNull);
    await finish(answers);
  });

  test('Application.serve hands both to the metrics', () async {
    late ServerEngine served;
    final done = app.serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 3,
      ),
      onStarted: (engine) => served = engine,
    );
    await waitFor(() => series('http_handler_limit') == 3);
    engine = served;
    final answers = await hold(4);
    await waitFor(() => engine.waitingRequests == 1);
    expect(series('http_requests_waiting'), 1);
    await finish(answers);
    await served.stop();
    await done;
  });
}

/// A pool that tells the handler limit who waits for it, as the drivers do.
final class _Pool {
  _Pool(this.size);

  final int size;
  int _taken = 0;
  final List<Completer<void>> _line = [];

  Future<void> use(Future<void> Function() query) async {
    final ended = ConnectionWaits.current?.begin(this, size);
    if (_taken == size) {
      final turn = Completer<void>();
      _line.add(turn);
      await turn.future;
    } else {
      _taken++;
    }
    ended?.call(connected: true);
    try {
      await query();
    } finally {
      if (_line.isEmpty) {
        _taken--;
      } else {
        _line.removeAt(0).complete();
      }
    }
  }
}
