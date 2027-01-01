import 'dart:async';
import 'dart:convert';
import 'dart:io';

// dart:io's HttpException is the one the client throws; the framework's
// (an HTTP error response) would shadow it.
import 'package:daravel/daravel.dart' hide HttpException;
import 'package:daravel/src/http/serve_clock.dart';
import 'package:test/test.dart';

import 'support/engine.dart';
import 'support/slow_to_close.dart';

/// The drain waits for the requests in flight, up to `shutdownTimeout`:
/// `HttpServer.close` ends with the listener, not with the connections whose
/// requests are still being handled, so [ServerEngine.stop] waits itself.
void main() {
  late HttpClient client;
  late MemoryHandler log;

  /// The names of the `/hold/{name}` requests whose handler has started,
  /// and what each of them waits for before it reads the database.
  late List<String> started;
  late Map<String, Completer<void>> holds;

  /// The engine the `/stop` route stops.
  ServerEngine? serving;

  /// Whether the stop `/stop-later` asked for, after its answer, has ended.
  var laterEnded = false;

  /// What a client gets whose connection the server closed under its
  /// request: which of the two depends on the platform.
  final closedByServer = anyOf(isA<HttpException>(), isA<SocketException>());

  Application build() =>
      Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            apiPrefix: '',
            health: '/up',
            api: (router) {
              router.get('/hold/{name}', (request) async {
                final name = request.routeParams['name']!;
                started.add(name);
                await (holds[name] = Completer<void>()).future;
                // The table is gone with an in-memory database that was
                // closed and opened again.
                final rows = await DB.select('select answer from drained');
                return '$name ${rows.single['answer']}';
              });
              router.get('/fast', (request) => 'ok');
              // Holds the event loop up at its end, and every timer with it.
              router.get('/late/{ms}', (request) async {
                final hold = holds['late'] = Completer<void>();
                started.add('late');
                await hold.future;
                sleep(
                  Duration(milliseconds: int.parse(request.routeParams['ms']!)),
                );
                return 'late';
              });
              // As a route that calls Application.restart.
              router.get('/stop', (request) async {
                await serving!.stop();
                return 'stopping';
              });
              // A timer of the request that fires after its answer.
              router.get('/stop-later', (request) {
                Timer(const Duration(milliseconds: 100), () {
                  unawaited(serving!.stop().then((_) => laterEnded = true));
                });
                return 'later';
              });
              // As a job run inline (the sync queue) that asks for it.
              router.get('/stop-in-job', (request) async {
                await Container.current.runScoped<void>(
                  'job',
                  (Scope _) => serving!.stop(),
                );
                return 'stopping';
              });
            },
          )
          .create();

  /// After boot: the facade reads the application booted last.
  Future<void> seed() async {
    await DB.statement('create table drained (answer integer)');
    await DB.statement('insert into drained (answer) values (42)');
  }

  Future<HttpClientResponse> get(int port, String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    return request.close();
  }

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  void releaseAll() {
    for (final hold in holds.values) {
      if (!hold.isCompleted) {
        hold.complete();
      }
    }
  }

  Future<ServerEngine> serve({
    required Duration shutdownTimeout,
    Duration drainGrace = const Duration(milliseconds: 250),
    int? maxConcurrency,
  }) async {
    final app = build();
    await app.boot();
    await seed();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: shutdownTimeout,
        drainGrace: drainGrace,
        maxConcurrency: maxConcurrency,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() {
      releaseAll();
      return engine.stop(force: true);
    });
    return serving = engine;
  }

  setUp(() {
    laterEnded = false;
    started = <String>[];
    holds = <String, Completer<void>>{};
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  });

  test('stop does not end while a request is in flight, and ends once it '
      'is answered', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final answer = get(engine.port!, '/hold/a');
    await waitFor(() => started.length == 1);

    var stopped = false;
    var done = false;
    unawaited(engine.done.then((_) => done = true));
    final stopping = engine.stop().then((_) => stopped = true);
    // Well past the drain grace (250 ms).
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(stopped, isFalse, reason: 'a request is still in flight');
    expect(done, isFalse, reason: 'what Application.serve waits for');
    expect(engine.inFlight, 1);

    holds['a']!.complete();
    final response = await answer;
    expect(response.statusCode, 200);
    expect(await utf8.decodeStream(response), 'a 42');
    await stopping;
    expect(done, isTrue);
    expect(engine.inFlight, 0);
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('stop waits for every request in flight, not for the first to '
      'end', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final a = get(engine.port!, '/hold/a');
    final b = get(engine.port!, '/hold/b');
    await waitFor(() => started.length == 2);

    var stopped = false;
    final stopping = engine.stop().then((_) => stopped = true);
    // Past the drain grace (250 ms): the drain now waits for a and b.
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(stopped, isFalse, reason: 'a and b are in flight');
    holds['a']!.complete();
    final first = await a;
    expect(first.statusCode, 200);
    await first.drain<void>();
    await waitFor(() => engine.inFlight == 1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(stopped, isFalse, reason: 'b is still in flight');

    holds['b']!.complete();
    final second = await b;
    expect(second.statusCode, 200);
    await second.drain<void>();
    await stopping.timeout(const Duration(seconds: 10));
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('a request that arrives within the drain grace, on a connection '
      'accepted before, is waited for', () async {
    final engine = await serve(
      shutdownTimeout: const Duration(seconds: 20),
      drainGrace: const Duration(seconds: 2),
    );
    final before = await get(engine.port!, '/fast');
    expect(before.statusCode, 200);
    await before.drain<void>();
    await waitFor(() => engine.inFlight == 0);

    var stopped = false;
    final stopping = engine.stop().then((_) => stopped = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // The client's kept connection: no new one is accepted any more.
    final held = get(engine.port!, '/hold/a');
    await waitFor(() => started.length == 1);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(stopped, isFalse, reason: 'a is in flight, the grace is over');

    holds['a']!.complete();
    final response = await held;
    expect(response.statusCode, 200);
    await response.drain<void>();
    await stopping.timeout(const Duration(seconds: 10));
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test(
    'half of the time that the grace is to leave is over when it is, also if '
    'the event loop comes back late and the grace goes on',
    () async {
      ServeClock.heldAt = 0;
      addTearDown(() => ServeClock.heldAt = null);
      final engine = await serve(
        shutdownTimeout: const Duration(seconds: 20),
        drainGrace: const Duration(seconds: 1),
      );
      // Two connections that stay.
      for (final response in await Future.wait([
        for (var n = 0; n < 2; n++) get(engine.port!, '/fast'),
      ])) {
        await response.drain<void>();
      }
      await waitFor(
        () =>
            engine.inFlight == 0 &&
            // Another engine keeps its connections to itself.
            (testEngine != 'io' || engine.openConnections == 2),
      );

      final stopping = engine.stop();
      await waitFor(() => engine.isInGrace);
      final statuses = <int>[];
      // That half is over after 10.5 seconds.
      for (final at in [10400, 10600]) {
        ServeClock.heldAt = at * 1000;
        final response = await get(engine.port!, '/fast');
        statuses.add(response.statusCode);
        await response.drain<void>();
      }
      expect(statuses, [200, 503]);
      await stopping;
    },
  );

  test('at the shutdown timeout the connections left are closed, the '
      'warning is logged and stop ends', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 1));
    final answer = get(engine.port!, '/hold/a');
    // The client sees its connection closed; observed below.
    final outcome = answer.then<Object>(
      (r) => r.statusCode,
      onError: (Object e) => e,
    );
    await waitFor(() => started.length == 1);

    final watch = Stopwatch()..start();
    await engine.stop();
    expect(
      watch.elapsed,
      greaterThanOrEqualTo(const Duration(milliseconds: 900)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), hasLength(1));
    expect(await outcome, closedByServer);
  });

  test('stop(force: true) does not wait for a request in flight', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final answer = get(engine.port!, '/hold/a');
    final outcome = answer.then<Object>(
      (r) => r.statusCode,
      onError: (Object e) => e,
    );
    await waitFor(() => started.length == 1);

    final watch = Stopwatch()..start();
    await engine.stop(force: true);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(await outcome, closedByServer);
  });

  test('a request that asks for the stop gets its answer: its future ends '
      'when no connection is accepted any more, and done waits for '
      'it', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    var done = false;
    unawaited(engine.done.then((_) => done = true));

    final watch = Stopwatch()..start();
    final response = await get(engine.port!, '/stop');
    expect(response.statusCode, 200);
    expect(await utf8.decodeStream(response), 'stopping');
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));

    await engine.done.timeout(const Duration(seconds: 10));
    expect(done, isTrue);
    expect(engine.inFlight, 0);
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('a request that asks for the stop while another is in flight: done '
      'waits for the other', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final held = get(engine.port!, '/hold/a');
    await waitFor(() => started.length == 1);
    var done = false;
    unawaited(engine.done.then((_) => done = true));

    final response = await get(engine.port!, '/stop');
    expect(response.statusCode, 200);
    await response.drain<void>();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(done, isFalse, reason: 'a is still in flight');

    holds['a']!.complete();
    final other = await held;
    expect(other.statusCode, 200);
    await other.drain<void>();
    await engine.done.timeout(const Duration(seconds: 10));
  });

  test('stop(force: true) while a drain waits ends the wait', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final answer = get(engine.port!, '/hold/a');
    final outcome = answer.then<Object>(
      (r) => r.statusCode,
      onError: (Object e) => e,
    );
    await waitFor(() => started.length == 1);

    final draining = engine.stop();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await engine.stop(force: true).timeout(const Duration(seconds: 5));
    await draining.timeout(const Duration(seconds: 5));
    expect(await outcome, closedByServer);
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  group('a request that waits for a handler (HTTP_MAX_CONCURRENCY) is not '
      'started any more', () {
    /// One request in the handler of [path], and one in line behind it.
    Future<(ServerEngine, List<Future<Object>>)> oneInLine(
      Duration shutdownTimeout, [
      String path = '/hold/a',
    ]) async {
      final engine = await serve(
        shutdownTimeout: shutdownTimeout,
        maxConcurrency: 1,
      );
      Future<Object> ask(String path) => get(engine.port!, path).then<Object>(
        (response) => response.statusCode,
        onError: (Object error) => error,
      );
      final first = ask(path);
      await waitFor(() => started.length == 1);
      final second = ask('/hold/b');
      await waitFor(() => engine.waitingRequests == 1);
      return (engine, [first, second]);
    }

    /// Its connection is closed, and it has left the server.
    Future<void> neverStarted(
      ServerEngine engine,
      List<Future<Object>> answers,
    ) async {
      for (final answer in answers) {
        expect(await answer, closedByServer);
      }
      releaseAll();
      await waitFor(() => engine.inFlight == 0 || started.length > 1);
      expect(started, hasLength(1));
      expect(engine.waitingRequests, 0);
      expect(engine.shedRequests, 0);
      expect(engine.writeFailures, lessThanOrEqualTo(1)); // Of the first.
    }

    test('after a stop with force', () async {
      final (engine, answers) = await oneInLine(const Duration(seconds: 20));
      await engine.stop(force: true);
      await neverStarted(engine, answers);
    });

    test('after a stop with force that ends an earlier one', () async {
      final (engine, answers) = await oneInLine(const Duration(seconds: 20));
      final draining = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await engine.stop(force: true);
      await draining;
      await neverStarted(engine, answers);
    });

    test('after SHUTDOWN_TIMEOUT', () async {
      final (engine, answers) = await oneInLine(
        const Duration(milliseconds: 500),
      );
      await engine.stop();
      await neverStarted(engine, answers);
    });

    test('after SHUTDOWN_TIMEOUT, also before its timer has told', () async {
      final (engine, answers) = await oneInLine(
        const Duration(milliseconds: 1000),
        '/late/1100',
      );
      final stopping = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      holds['late']!.complete();
      await stopping;
      // Its work was done: that it is told so late harms nobody. And who gets
      // no turn hears so, unless its connection is closed already.
      expect(await answers.first, anyOf(200, closedByServer));
      expect(await answers.last, anyOf(503, closedByServer));
      expect(started, ['late']);
      expect(engine.inFlight, 0);
    });

    test('but it is within the time of a stop', () async {
      final (engine, answers) = await oneInLine(const Duration(seconds: 20));
      final stopping = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      holds['a']!.complete();
      await waitFor(() => started.length == 2);
      holds['b']!.complete();
      expect(await Future.wait(answers), [200, 200]);
      await stopping;
    });
  });

  test('a listener that closes slowly holds up neither a stop beyond its '
      'timeout nor one that is forced', () async {
    if (dartIoOnly('the native engines listen by themselves') case final why?) {
      markTestSkipped(why);
      return;
    }
    for (final forced in [false, true]) {
      final app = build();
      await app.boot();
      addTearDown(app.shutdown);
      final slow = SlowToClose();
      final engine = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          shutdownTimeout: Duration(milliseconds: forced ? 20000 : 300),
          shared: false, // One listener.
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await slow.boundBy(engine.start);
      final watch = Stopwatch()..start();
      final stopping = engine.stop();
      if (forced) {
        await waitFor(() => slow.isClosing);
        await engine.stop(force: true);
      }
      await stopping;
      expect(watch.elapsedMilliseconds, lessThan(forced ? 5000 : 1200));
      slow.closed.complete();
    }
  });

  test('stop(force: true) asked within the drain grace ends the '
      'grace', () async {
    final engine = await serve(
      shutdownTimeout: const Duration(seconds: 20),
      drainGrace: const Duration(seconds: 10),
    );
    final answer = get(engine.port!, '/hold/a');
    final outcome = answer.then<Object>(
      (r) => r.statusCode,
      onError: (Object e) => e,
    );
    await waitFor(() => started.length == 1);

    final draining = engine.stop();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final watch = Stopwatch()..start();
    await engine.stop(force: true).timeout(const Duration(seconds: 5));
    await draining.timeout(const Duration(seconds: 5));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(await outcome, closedByServer);
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('stop(force: true) asked before the grace of an earlier stop has '
      'begun leaves the grace out', () async {
    final engine = await serve(
      shutdownTimeout: const Duration(seconds: 20),
      drainGrace: const Duration(seconds: 10),
    );
    final answer = get(engine.port!, '/hold/a');
    final outcome = answer.then<Object>(
      (r) => r.statusCode,
      onError: (Object e) => e,
    );
    await waitFor(() => started.length == 1);

    final draining = engine.stop();
    // In the same turn: the drain has not reached its grace yet.
    final forced = engine.stop(force: true);
    await forced.timeout(const Duration(seconds: 5));
    await draining.timeout(const Duration(seconds: 5));
    expect(await outcome, closedByServer);
  });

  test('a stop asked by a timer of a request already answered is not asked '
      'from a request: its future waits for the requests in '
      'flight', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final held = get(engine.port!, '/hold/a');
    await waitFor(() => started.length == 1);

    final response = await get(engine.port!, '/stop-later');
    expect(response.statusCode, 200);
    await response.drain<void>();
    // Past the timer (100 ms) and the drain grace (250 ms).
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    expect(laterEnded, isFalse, reason: 'a is still in flight');

    holds['a']!.complete();
    final other = await held;
    expect(other.statusCode, 200);
    await other.drain<void>();
    await engine.done.timeout(const Duration(seconds: 10));
    await waitFor(() => laterEnded);
  });

  test('a request that asks for the stop from a scope opened within it (a '
      'job run inline) gets its answer too', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));

    final watch = Stopwatch()..start();
    final response = await get(engine.port!, '/stop-in-job');
    expect(response.statusCode, 200);
    expect(await utf8.decodeStream(response), 'stopping');
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));

    await engine.done.timeout(const Duration(seconds: 10));
    expect(engine.inFlight, 0);
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('with nothing in flight stop ends after the drain grace', () async {
    final engine = await serve(shutdownTimeout: const Duration(seconds: 20));
    final response = await get(engine.port!, '/fast');
    expect(response.statusCode, 200);
    await response.drain<void>();
    await waitFor(() => engine.inFlight == 0);

    final watch = Stopwatch()..start();
    await engine.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(log.matching(LogLevel.warning, 'Shutdown timeout'), isEmpty);
  });

  test('Application.shutdown closes the database only after the request in '
      'flight was answered', () async {
    final app = build();
    await app.boot();
    await seed();
    final served = app.serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 20),
      ),
    );
    addTearDown(releaseAll);
    while (app.engine?.port == null) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final answer = get(app.engine!.port!, '/hold/a');
    await waitFor(() => started.length == 1);

    final shutting = app.shutdown();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    holds['a']!.complete();
    final response = await answer;
    final body = await utf8.decodeStream(response);
    expect(response.statusCode, 200, reason: body);
    expect(body, 'a 42');
    await shutting;
    await served;
  });
}
