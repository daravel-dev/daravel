import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';
import 'support/websocket_counts.dart';

/// SQLite that reports, as a pooled driver does, that its selects, inserts
/// and transactions waited [wait] for a connection (`PoolWaitProbe`).
/// [execute] reports nothing, as a driver without a pool (SQLite itself):
/// it stands for a query on an unpooled connection.
final class _WaitingSqlite implements DatabaseDriver {
  _WaitingSqlite(this._inner);

  final SqliteDriver _inner;

  static Duration wait = Duration.zero;

  Future<T> _waited<T>(Future<T> Function() run) {
    PoolWaitProbe.current?.waited = wait;
    return run();
  }

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _waited(() => _inner.select(sql, bindings));
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _inner.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _waited(() => _inner.insertGetId(sql, bindings));
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _waited(() => _inner.transaction(body));
}

/// `HTTP_MAX_QUEUE_DELAY` where an engine is told of waits for a pooled
/// connection, and such a wait over it. A machine that halts for a moment puts
/// the event loop behind, which counts like a wait. These are far longer, and
/// cost no time: nobody waits.
const Duration _poolLimit = Duration(seconds: 2);
const Duration _longWait = Duration(seconds: 5);

/// `HTTP_MAX_IN_FLIGHT`: a worker refuses the request above its limit with
/// `503` before routing, keeps answering the health probes, and frees the
/// slot once the response (and terminate phase) is done.
void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  late Application app;
  late ServerEngine engine;
  late MemoryHandler log;
  late Completer<void> gate;
  late HttpClient client;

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
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() async {
    gate = Completer<void>();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
            });
            router.get('/fast', (request) => 'ok');
            // SQLite answers without a turn of the event loop.
            router.get(
              '/query',
              (request) async => {'rows': await DB.select('SELECT 1 AS n')},
            );
            // Synchronous work: the request never yields, so it is never
            // "in flight" for a second request, yet it stalls the loop.
            router.get('/spin', (request) {
              final until = DateTime.now().add(
                const Duration(milliseconds: 40),
              );
              while (DateTime.now().isBefore(until)) {}
              return 'spun';
            });
            router.ws('/socket', (socket, request) async {
              await socket.first;
              await socket.close();
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    log = MemoryHandler();
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: 2,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
      onShed: app.container.make<AppMetrics>().recordShed,
    );
    await engine.start();
    addTearDown(() {
      if (!gate.isCompleted) {
        gate.complete();
      }
      return engine.stop();
    });
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  });

  /// The status of [path] on each of [count] connections, whose requests are
  /// all there before the server looks: the native engine then reads them in
  /// one turn. [then] runs before it does.
  Future<List<int>> together(
    int count,
    String path, {
    void Function()? then,
    String connection = 'keep-alive',
  }) async {
    final sockets = await Future.wait([
      for (var n = 0; n < count; n++) Socket.connect('127.0.0.1', engine.port!),
    ]);
    final answers = [
      for (final socket in sockets)
        utf8.decoder
            .bind(socket)
            .transform(const LineSplitter())
            .first
            .whenComplete(socket.destroy),
    ];
    for (final socket in sockets) {
      socket.write(
        'GET $path HTTP/1.1\r\nHost: localhost\r\n'
        'Connection: $connection\r\n\r\n',
      );
    }
    // All of it in one turn of the event loop, which is the server's as well:
    // it cannot have looked at any of them before the wait is over.
    final watch = Stopwatch()..start();
    while (watch.elapsedMilliseconds < 50) {}
    then?.call();
    return [
      for (final answer in await Future.wait(answers))
        int.parse(answer.split(' ')[1]),
    ];
  }

  final laterTurn = testEngine == 'io' && Platform.isWindows
      ? 'on Windows dart:io hears of the end of a write in a later turn, and '
            'the request is in flight until then'
      : null;
  for (final path in ['/fast', '/query']) {
    for (final connection in ['keep-alive', 'close']) {
      test('requests that wait for nothing are not in flight next to each '
          'other, however many come at once: $path, $connection', () async {
        expect(
          await together(40, path, connection: connection),
          List.filled(40, 200),
        );
        expect(engine.shedRequests, 0);
      }, skip: laterTurn);
    }

    test('nor are they in a stop, which answers them all: $path', () async {
      late Future<void> stopping;
      expect(
        await together(40, path, then: () => stopping = engine.stop()),
        List.filled(40, 200),
      );
      await stopping;
      expect(engine.shedRequests, 0);
    }, skip: laterTurn);
  }

  test('of requests that come at once and wait, as many are taken as the '
      'limit lets in', () async {
    final statuses = together(40, '/block');
    await waitFor(() => engine.shedRequests == 38);
    expect(engine.inFlight, 2);
    gate.complete();
    expect((await statuses).where((status) => status == 200), hasLength(2));
  });

  test(
    'refuses the request above the limit with 503 and Retry-After',
    () async {
      final held = [get('/block'), get('/block')];
      await waitFor(() => engine.inFlight == 2);

      final refused = await get('/fast');
      expect(refused.statusCode, 503);
      expect(
        refused.headers.value(HttpHeaders.retryAfterHeader),
        anyOf('1', '2', '3'),
      );
      expect(refused.headers.contentType?.mimeType, 'application/json');
      expect(refused.headers.value(HttpHeaders.cacheControlHeader), 'no-store');
      final body = jsonDecode(await utf8.decodeStream(refused));
      expect(body, {'message': 'Service Unavailable'});
      expect(engine.shedRequests, 1);
      expect(engine.inFlight, 2, reason: 'a refused request takes no slot');

      gate.complete();
      for (final response in await Future.wait(held)) {
        expect(response.statusCode, 200);
        await response.drain<void>();
      }
      await waitFor(() => engine.inFlight == 0);

      final again = await get('/fast');
      expect(again.statusCode, 200);
      await again.drain<void>();
      expect(engine.shedRequests, 1);
    },
  );

  test('spreads Retry-After over 1 to 3 seconds, so that the refused clients '
      'do not return in the same second', () async {
    final held = [get('/block'), get('/block')];
    await waitFor(() => engine.inFlight == 2);

    final counts = <String?, int>{};
    for (var i = 0; i < 9; i++) {
      final refused = await get('/fast');
      final after = refused.headers.value(HttpHeaders.retryAfterHeader);
      counts[after] = (counts[after] ?? 0) + 1;
      await refused.drain<void>();
    }
    expect(counts, {'1': 3, '2': 3, '3': 3});

    gate.complete();
    for (final response in await Future.wait(held)) {
      await response.drain<void>();
    }
  });

  test('never refuses the health probes', () async {
    final held = [get('/block'), get('/block')];
    await waitFor(() => engine.inFlight == 2);

    final live = await get('/up');
    expect(live.statusCode, 200);
    await live.drain<void>();
    final ready = await get('/up/ready');
    expect(ready.statusCode, 200);
    await ready.drain<void>();
    expect(engine.shedRequests, 0);

    gate.complete();
    for (final response in await Future.wait(held)) {
      await response.drain<void>();
    }
  });

  test(
    'logs the refusal at most once a second and counts the metric',
    () async {
      final held = [get('/block'), get('/block')];
      await waitFor(() => engine.inFlight == 2);

      for (var i = 0; i < 5; i++) {
        await (await get('/fast')).drain<void>();
      }
      expect(engine.shedRequests, 5);
      final warnings = log.records.where(
        (r) =>
            r.level == LogLevel.warning && r.message.contains('Load shedding'),
      );
      expect(warnings.length, 1);
      expect(warnings.first.message, contains('2 requests in flight'));
      expect(warnings.first.message, contains('GET /fast'));
      final metrics = app.container.make<AppMetrics>().registry.render();
      expect(
        metrics,
        matches(RegExp(r'http_requests_shed_total{worker="[^"]+"} 5')),
      );

      gate.complete();
      for (final response in await Future.wait(held)) {
        await response.drain<void>();
      }
    },
  );

  /// Writes [requests] one after another on one raw connection, each after
  /// the answer to the one before, and returns the text received and a
  /// function that says whether the server has closed the connection.
  Future<(String, bool Function())> onOneConnection(
    List<String> requests,
  ) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final received = StringBuffer();
    var closed = false;
    socket.listen(
      (data) => received.write(latin1.decode(data)),
      onDone: () => closed = true,
    );
    final answer = RegExp(r'HTTP/1\.1 \d{3}[\s\S]*?\{"message":[^}]*\}');
    for (final (i, request) in requests.indexed) {
      socket.write(request);
      await waitFor(
        () => answer.allMatches(received.toString()).length > i || closed,
      );
    }
    return (received.toString(), () => closed);
  }

  test('a refused request without a body keeps its keep-alive connection, '
      'with or without Content-Length', () async {
    final held = [get('/block'), get('/block')];
    await waitFor(() => engine.inFlight == 2);

    // As every client sends a GET: no Content-Length, no body.
    const bare = 'GET /fast HTTP/1.1\r\nHost: x\r\n\r\n';
    const zero = 'GET /fast HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n';
    final (text, closed) = await onOneConnection([bare, bare, zero]);
    expect(RegExp('HTTP/1.1 503').allMatches(text).length, 3, reason: text);
    expect(text, isNot(contains('connection: close')), reason: text);
    // Long enough for a close after the last answer to arrive.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(closed(), isFalse, reason: 'the connection is kept');
    expect(engine.shedRequests, 3);

    gate.complete();
    for (final response in await Future.wait(held)) {
      await response.drain<void>();
    }
  });

  for (final (encoding, length) in [
    ('chunked', ''),
    ('Chunked', ''),
    ('gzip, chunked', ''),
    // dart:io keeps the Content-Length and still reads a chunked body.
    // A Content-Length next to chunked is refused as malformed framing
    // (400) before it can be shed.
    ('Chunked', 'Content-Length: 0\r\n'),
  ]) {
    test('a refused request with an unfinished body sent with '
        '${length.isEmpty ? '' : 'Content-Length: 0 and '}'
        'Transfer-Encoding: $encoding is answered at once, then its '
        'connection is closed', () async {
      final held = [get('/block'), get('/block')];
      await waitFor(() => engine.inFlight == 2);

      final unfinished =
          'POST /fast HTTP/1.1\r\nHost: x\r\n$length'
          'Transfer-Encoding: $encoding\r\n\r\n5\r\nhello\r\n';
      final (text, closed) = await onOneConnection([unfinished]);
      expect(
        text,
        startsWith(length.isEmpty ? 'HTTP/1.1 503' : 'HTTP/1.1 400'),
        reason: text,
      );
      if (length.isEmpty) {
        expect(text, matches(RegExp(r'retry-after: [123]\r\n')), reason: text);
        expect(text, contains('content-type: application/json'), reason: text);
        expect(text, contains('cache-control: no-store'), reason: text);
      }
      expect(text, contains('connection: close'), reason: text);
      await waitFor(closed); // A body still arriving is not kept.

      gate.complete();
      for (final response in await Future.wait(held)) {
        await response.drain<void>();
      }
    });
  }

  for (final length in ['', 'Content-Length: 0\r\n']) {
    test('a request with an unfinished body sent with '
        '${length.isEmpty ? '' : 'Content-Length: 0 and '}'
        'Transfer-Encoding: Chunked is answered without waiting for all of '
        'it', () async {
      // `GET /fast` reads no body: the normal path answers without it.
      final unfinished =
          'GET /fast HTTP/1.1\r\nHost: x\r\n$length'
          'Transfer-Encoding: Chunked\r\n\r\n5\r\nhello\r\n';
      final (text, closed) = await onOneConnection([unfinished]);
      // With a Content-Length next to chunked: refused as malformed
      // framing.
      expect(
        text,
        startsWith(length.isEmpty ? 'HTTP/1.1 200' : 'HTTP/1.1 400'),
        reason: text,
      );
      await waitFor(closed); // A body still arriving is not kept.
      await waitFor(() => engine.inFlight == 0); // The slot is given back.
    });
  }

  test('an open WebSocket holds a socket, not a slot', () async {
    if (dartIoOnly('relic_native does not serve WebSockets') case final why?) {
      markTestSkipped(why);
      return;
    }
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${engine.port}/socket',
    );
    addTearDown(() => socket.close());
    await waitFor(() => engine.openWebSockets == 1);
    expect(engine.inFlight, 0);

    final held = [get('/block'), get('/block')];
    await waitFor(() => engine.inFlight == 2);
    expect((await get('/fast')).statusCode, 503);

    gate.complete();
    for (final response in await Future.wait(held)) {
      await response.drain<void>();
    }
    socket.add('bye');
    // Listening consumes the server's close frame; `done` alone would wait.
    await socket.drain<void>();
    await waitFor(() => engine.openWebSockets == 0);
  });

  test('a worker without a limit never sheds', () async {
    await engine.stop();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
    );
    await engine.start();

    final held = [get('/block'), get('/block'), get('/block')];
    await waitFor(() => engine.inFlight == 3);
    final response = await get('/fast');
    expect(response.statusCode, 200);
    await response.drain<void>();
    expect(engine.shedRequests, 0);

    gate.complete();
    for (final response in await Future.wait(held)) {
      await response.drain<void>();
    }
  });

  group('HTTP_MAX_QUEUE_DELAY', () {
    late ServerEngine lagged;

    setUp(() async {
      lagged = ServerEngine(
        app,
        const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          maxQueueDelay: Duration(milliseconds: 30),
        ),
        kernel: app.kernel,
        logger: Logger(handlers: [log]),
      );
      await lagged.start();
      addTearDown(lagged.stop);
    });

    Future<HttpClientResponse> getLagged(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${lagged.port}$path'),
      );
      return request.close();
    }

    /// Waits for the loop to be under the limit, then asks for `/fast` and
    /// expects a 200 with no request shed in between. The lag is read when
    /// the request reaches the engine, a moment after the check, and a slow
    /// runner's timers can run a tick late again in between; an attempt
    /// shed by such a spike is retried. An engine that keeps shedding fails
    /// here.
    Future<void> expectServedOnceCaughtUp() async {
      const limit = Duration(milliseconds: 30);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      var status = 0;
      var shedBefore = -1;
      while (status != 200 && DateTime.now().isBefore(deadline)) {
        await waitFor(() => lagged.queueDelay < limit);
        shedBefore = lagged.shedRequests;
        final response = await getLagged('/fast');
        status = response.statusCode;
        await response.drain<void>();
      }
      expect(status, 200, reason: 'requests are served');
      expect(
        lagged.shedRequests,
        shedBefore,
        reason: 'nothing shed after a reading under the limit',
      );
    }

    test('synchronous work never counts as in flight', () async {
      expect(lagged.inFlight, 0);
      final response = await getLagged('/spin');
      expect(response.statusCode, 200);
      await response.drain<void>();
      // The slot is held until terminate() has run, which can be after the
      // client has read the response.
      await waitFor(() => lagged.inFlight == 0);
    });

    test('sheds when the event loop falls behind, recovers after', () async {
      if (dartIoOnly(
            'the native engine hands over the requests it read in one go together, so a burst is admitted before the first of them has run',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      // Start from a loop that has caught up with setUp (boot, two engines
      // binding): on a slow runner its lag alone could shed the first
      // request.
      await waitFor(() => lagged.queueDelay < const Duration(milliseconds: 30));
      // 12 × 40 ms of synchronous work queued at once: the loop is ~400 ms
      // behind by the end, far above the 30 ms limit.
      final flood = [for (var i = 0; i < 12; i++) getLagged('/spin')];
      final statuses = <int>[];
      for (final response in await Future.wait(flood)) {
        statuses.add(response.statusCode);
        await response.drain<void>();
      }
      expect(statuses, contains(503));
      expect(statuses, contains(200), reason: 'the first requests are served');
      expect(lagged.shedRequests, greaterThan(0));
      expect(lagged.shedRequests, lessThan(12));
      final warning = log.records.firstWhere(
        (r) => r.message.contains('Load shedding'),
      );
      expect(warning.message, matches(r'waited \d+ms for the event loop'));

      // Recovery: once the loop has caught up, requests are served again.
      await expectServedOnceCaughtUp();
    });

    test('an idle loop does not shed', () async {
      // queueDelay is how late the 5 ms lag tick ran (a moving average), or
      // how overdue the next tick is at the moment it is read. An idle loop
      // has no work queued, but a busy runner can still run its timer late:
      // macOS coalesces timers, and one reading there was 25 ms. What an
      // idle loop must do is come back under the limit and serve.
      await expectServedOnceCaughtUp();
    });

    test('the lag timer does not run before the first request', () {
      expect(lagged.lagTimerActive, isFalse);
      expect(lagged.queueDelay, Duration.zero);
    });

    test('the lag timer stops once the engine has been idle, and starts again '
        'with the next request', () async {
      for (var n = 0; n < 2; n++) {
        gate = Completer<void>();
        final pending = getLagged('/block');
        await waitFor(() => lagged.inFlight == 1);
        expect(lagged.lagTimerActive, isTrue);
        gate.complete();
        final response = await pending;
        expect(response.statusCode, 200);
        await response.drain<void>();
        // A few ticks after it, or lagIdleStop (1 s) on a machine whose
        // timers are late; waitFor allows 5 s.
        await waitFor(() => !lagged.lagTimerActive);
        expect(lagged.queueDelay, Duration.zero);
      }
      expect(lagged.shedRequests, 0);
    });

    test('an idle gap is not lag: the first request after the timer stopped is '
        'served', () async {
      final warmUp = await getLagged('/fast');
      expect(warmUp.statusCode, 200);
      await warmUp.drain<void>();
      await waitFor(() => !lagged.lagTimerActive);
      final shedBefore = lagged.shedRequests;

      // Block the loop while idle, far above the 30 ms limit.
      final blocked = Stopwatch()..start();
      while (blocked.elapsed < const Duration(milliseconds: 500)) {}

      // The timer is stopped, so the first request is served whatever the
      // loop did meanwhile.
      final first = await getLagged('/fast');
      expect(first.statusCode, 200);
      await first.drain<void>();
      expect(lagged.shedRequests, shedBefore);

      // The second request reads the lag measured since the restart: a
      // timer restarted from where it stopped would see the whole gap (half
      // a second and more) as lag and shed it. A slow runner's timer can
      // run late by itself and shed here too, but by tens of milliseconds.
      final second = await getLagged('/fast');
      await second.drain<void>();
      if (second.statusCode != 200) {
        final warning = log.records.lastWhere(
          (r) => r.message.contains('Load shedding'),
        );
        final waited = RegExp(r'waited (\d+)ms for the event loop')
            .firstMatch(warning.message);
        expect(waited, isNotNull, reason: warning.message);
        expect(
          int.parse(waited!.group(1)!),
          lessThan(400),
          reason: 'the idle gap was read as lag: ${warning.message}',
        );
      }
    });

    test('the lag timer does not stop while the loop is behind', () async {
      // Work that blocks the loop with no request in flight, for longer
      // than lagIdleStop, while the timer still runs: the tick that follows
      // finds the engine idle for long enough to stop, and far behind.
      var blockedWhileActive = false;
      for (var attempt = 0; attempt < 5 && !blockedWhileActive; attempt++) {
        final response = await getLagged('/fast');
        expect(response.statusCode, 200);
        await response.drain<void>();
        // At once: the timer runs for a few ticks only.
        while (lagged.inFlight > 0) {
          await Future<void>.delayed(Duration.zero);
        }
        if (!lagged.lagTimerActive) {
          continue;
        }
        blockedWhileActive = true;
        final blocked = Stopwatch()..start();
        while (blocked.elapsed <
            ServerEngine.lagIdleStop + const Duration(milliseconds: 200)) {}
      }
      expect(blockedWhileActive, isTrue);
      // The overdue tick runs before this timer does.
      await Future<void>.delayed(Duration.zero);
      expect(lagged.lagTimerActive, isTrue);
      expect(lagged.queueDelay, greaterThan(const Duration(milliseconds: 30)));

      // Once the loop has caught up, the timer stops.
      await waitFor(() => !lagged.lagTimerActive);
      expect(lagged.queueDelay, Duration.zero);
    });

    test('the lag timer runs for as long as a request is in flight', () async {
      final pending = getLagged('/block');
      await waitFor(() => lagged.inFlight == 1);
      await Future<void>.delayed(
        ServerEngine.lagIdleStop + const Duration(milliseconds: 300),
      );
      expect(lagged.inFlight, 1);
      expect(lagged.lagTimerActive, isTrue);
      gate.complete();
      final response = await pending;
      expect(response.statusCode, 200);
      await response.drain<void>();
      await waitFor(() => !lagged.lagTimerActive);
      expect(lagged.inFlight, 0);
    });

    test('queueDelay is zero once the engine has stopped', () async {
      // A request in flight keeps the timer running.
      final pending = getLagged('/block');
      await waitFor(() => lagged.inFlight == 1);
      // Put the loop behind while the timer runs, then let the late tick
      // run: the measured lag is far from zero when stop() is called.
      final blocked = Stopwatch()..start();
      while (blocked.elapsed < const Duration(milliseconds: 300)) {}
      await Future<void>.delayed(Duration.zero);
      expect(lagged.lagTimerActive, isTrue);
      expect(lagged.queueDelay, greaterThan(Duration.zero));

      gate.complete();
      await (await pending).drain<void>();
      await lagged.stop();
      expect(lagged.lagTimerActive, isFalse);
      expect(lagged.queueDelay, Duration.zero);
    });

    test('queueDelay falls as soon as the loop has caught up, also when its '
        'turns are long', () async {
      // A request in flight keeps the timer running.
      final pending = getLagged('/block');
      await waitFor(() => lagged.inFlight == 1);
      void block(int ms) {
        final blocked = Stopwatch()..start();
        while (blocked.elapsedMilliseconds < ms) {}
      }

      Future<void> turn(int ms) async {
        block(ms);
        // Long enough for the tick that fell due to be told, and to run.
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }

      block(2400);
      // Before the loop goes on: of the ticks that fell due one is late, and
      // one after it may be on time already.
      expect(lagged.queueDelay, greaterThan(const Duration(milliseconds: 500)));
      // The loop is not further behind than its turns take, whatever makes one
      // of them long. An average would have 250 ms left, after 130.
      final turns = Stopwatch()..start();
      for (var n = 0; n < 3; n++) {
        await turn(40);
      }
      expect(lagged.queueDelay, lessThan(turns.elapsed));
      expect(lagged.lagTimerActive, isTrue);
      gate.complete();
      await (await pending).drain<void>();
    });

    test('an engine without maxQueueDelay never starts the timer', () async {
      final response = await get('/fast');
      expect(response.statusCode, 200);
      await response.drain<void>();
      expect(engine.lagTimerActive, isFalse);
    });
  });

  group('pool waits', () {
    late ServerEngine pooled;

    setUp(() async {
      pooled = ServerEngine(
        app,
        const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          maxQueueDelay: _poolLimit,
        ),
        kernel: app.kernel,
        logger: Logger(handlers: [log]),
      );
      await pooled.start();
      addTearDown(pooled.stop);
    });

    Future<int> status(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${pooled.port}$path'),
      );
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    test('sheds while every query of an interval waited longer than the '
        'limit for a pooled connection, and recovers after', () async {
      // A request in flight keeps the lag timer running all along.
      final held = status('/block');
      await waitFor(() => pooled.inFlight == 1);
      var refused = false;
      final trying = Stopwatch()..start();
      while (!refused && trying.elapsed < const Duration(seconds: 3)) {
        pooled.recordPoolWait(_longWait);
        refused = await status('/fast') == 503;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(refused, isTrue, reason: 'queries waited 5 s, limit 2 s');
      final warning = log.records.lastWhere(
        (r) => r.message.contains('Load shedding'),
      );
      expect(warning.message, contains('for a database connection'));
      expect(warning.message, contains('HTTP_MAX_QUEUE_DELAY=2000ms'));

      // No query waits any more: the next intervals, without a wait, end
      // the shedding while the traffic goes on.
      var refusals = 0;
      while (refusals < 20 && await status('/fast') != 200) {
        refusals++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        refusals,
        lessThan(20),
        reason: 'the intervals end it, not a timer that stopped',
      );
      expect(pooled.lagTimerActive, isTrue);
      gate.complete();
      expect(await held, 200);
    });

    test('one query of the interval served without a long wait means no '
        'standing queue', () async {
      expect(await status('/fast'), 200);
      final shedBefore = pooled.shedRequests;
      final running = Stopwatch()..start();
      while (running.elapsed < const Duration(milliseconds: 600)) {
        pooled
          ..recordPoolWait(_longWait)
          ..recordPoolWait(Duration.zero);
        expect(
          pooled.queueDelay,
          lessThan(_poolLimit),
          reason: 'the minimum of the interval counts, not the longest wait',
        );
        await status('/fast');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        log.records.where((r) => r.message.contains('database connection')),
        isEmpty,
      );
      expect(pooled.shedRequests - shedBefore, lessThan(3));
    });

    test('a stopped engine reports no pool wait', () async {
      expect(await status('/fast'), 200);
      final trying = Stopwatch()..start();
      while (pooled.queueDelay < _longWait &&
          trying.elapsed < const Duration(seconds: 3)) {
        pooled.recordPoolWait(_longWait);
        await status('/fast');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(pooled.queueDelay, _longWait);
      // At once: in the grace of a drain two intervals would end it.
      await pooled.stop(force: true);
      expect(pooled.lagTimerActive, isFalse);
      expect(pooled.queueDelay, Duration.zero, reason: 'nothing measured');
    });

    test('one slow checkout alone sheds nothing', () async {
      // A pool that opens a connection for this query (a reconnect) makes
      // it wait long once; the requests after it are no queue.
      expect(await status('/fast'), 200);
      pooled.recordPoolWait(_longWait);
      final running = Stopwatch()..start();
      while (running.elapsed < const Duration(milliseconds: 400)) {
        expect(
          pooled.queueDelay,
          lessThan(_poolLimit),
          reason: 'one wait is not a standing queue',
        );
        await status('/fast');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(
        log.records.where((r) => r.message.contains('database connection')),
        isEmpty,
      );
    });

    test('the queries that waited for one reconnect shed nothing', () async {
      // Several queries waiting for the same new connection: one interval
      // of long waits, and no query after them.
      expect(await status('/fast'), 200);
      for (var i = 0; i < 5; i++) {
        pooled.recordPoolWait(_longWait);
      }
      final running = Stopwatch()..start();
      while (running.elapsed < const Duration(milliseconds: 400)) {
        expect(
          pooled.queueDelay,
          lessThan(_poolLimit),
          reason: 'one interval of long waits is not a standing queue',
        );
        await status('/fast');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(
        log.records.where((r) => r.message.contains('database connection')),
        isEmpty,
      );
    });

    test('one slow checkout in each interval is no queue either', () async {
      expect(await status('/fast'), 200);
      final running = Stopwatch()..start();
      pooled.recordPoolWait(_longWait);
      final sinceLast = Stopwatch()..start();
      while (running.elapsed < const Duration(milliseconds: 600)) {
        // So far apart, no interval has two of them.
        if (sinceLast.elapsed >= ServerEngine.poolWaitInterval) {
          pooled.recordPoolWait(_longWait);
          sinceLast.reset();
        }
        expect(
          pooled.queueDelay,
          lessThan(_poolLimit),
          reason: 'a queue has more than one waiter',
        );
        await status('/fast');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    });

    test('waits reported while the engine is idle do not count', () async {
      pooled.recordPoolWait(const Duration(seconds: 5));
      expect(pooled.queueDelay, Duration.zero);
      expect(await status('/fast'), 200);
    });

    test('an engine without maxQueueDelay ignores them', () async {
      expect(await status('/fast'), 200);
      engine.recordPoolWait(const Duration(seconds: 5));
      expect(engine.queueDelay, Duration.zero);
      expect((await get('/fast')).statusCode, 200);
    });
  });

  test('Application.serve reports the pool waits of its queries to the '
      'engine', () async {
    _WaitingSqlite.wait = Duration.zero;
    addTearDown(() => _WaitingSqlite.wait = Duration.zero);
    final waiting = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withDatabaseDrivers({
          'sqlite': (name, connection) =>
              _WaitingSqlite(SqliteDriver.fromConfig(name, connection)),
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/query', (request) async {
              await DB.select('SELECT 1');
              return 'queried';
            });
            router.get('/transaction', (request) async {
              await DB.transaction(() => DB.select('SELECT 1'));
              return 'committed';
            });
            // A savepoint and a query inside the transaction wait for no
            // connection: only the transaction's own wait counts.
            router.get('/nested', (request) async {
              await DB.transaction(
                () => DB.transaction(() => DB.select('SELECT 1')),
              );
              return 'nested';
            });
            // Queries on an unpooled connection report no wait: they say
            // nothing about the pool, and do not end its standing queue.
            router.get('/mixed', (request) async {
              await DB.select('SELECT 1');
              for (var i = 0; i < 3; i++) {
                await DB.statement('SELECT 1');
              }
              return 'mixed';
            });
          },
        )
        .create();
    final started = Completer<ServerEngine>();
    final serving = waiting.serve(
      options: const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: _poolLimit,
      ),
      onStarted: started.complete,
    );
    // A serve that fails to boot fails the test instead of a timeout.
    unawaited(serving.catchError(started.completeError));
    final served = await started.future;
    addTearDown(() async {
      await served.stop();
      await serving;
    });
    Future<int> status(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${served.port}$path'),
      );
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    // Queries that got their connection at once: nothing is shed.
    for (var i = 0; i < 20; i++) {
      expect(await status('/query'), 200);
    }
    expect(served.shedRequests, 0);

    for (final path in ['/query', '/transaction', '/nested', '/mixed']) {
      _WaitingSqlite.wait = Duration.zero;
      await waitFor(() => served.queueDelay < _poolLimit);
      _WaitingSqlite.wait = _longWait;
      var refused = false;
      final trying = Stopwatch()..start();
      while (!refused && trying.elapsed < const Duration(seconds: 3)) {
        refused = await status(path) == 503;
      }
      expect(refused, isTrue, reason: '$path waited 5 s for a connection');
    }
  });

  test('never refuses the broadcasting publish endpoint', () async {
    const appId = '1001';
    const key = 'shed-key';
    const secret = 'shed-secret';
    final reverb = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'REVERB_APP_ID': appId,
          'REVERB_APP_KEY': key,
          'REVERB_APP_SECRET': secret,
        })
        .withBroadcasting()
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
            });
            router.get('/fast', (request) => 'ok');
          },
        )
        .create();
    await reverb.boot();
    addTearDown(reverb.shutdown);
    final full = ServerEngine(
      reverb,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: 1,
      ),
      kernel: reverb.kernel,
      logger: Logger(handlers: [log]),
    );
    await full.start();
    addTearDown(full.stop);

    /// A signed `POST`, as another server's `BroadcastManager` sends it.
    Future<int> publish(String path, String body) async {
      final signed = PusherSignature.signRequest(
        key: key,
        secret: secret,
        method: 'POST',
        path: path,
        body: body,
      );
      final request = await client.postUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: full.port,
          path: path,
          queryParameters: signed,
        ),
      );
      request.headers.contentType = ContentType.json;
      request.write(body);
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    }

    final held = (await client.getUrl(
      Uri.parse('http://127.0.0.1:${full.port}/block'),
    )).close();
    await waitFor(() => full.inFlight == 1);
    final refused = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:${full.port}/fast'),
    )).close();
    expect(refused.statusCode, 503);
    await refused.drain<void>();

    final event = jsonEncode({
      'name': 'shipped',
      'data': '{}',
      'channels': ['orders'],
    });
    expect(await publish('/apps/$appId/events', event), 200);
    expect(
      await publish(
        '/apps/$appId/batch_events',
        jsonEncode({
          'batch': [
            {'name': 'shipped', 'data': '{}', 'channel': 'orders'},
          ],
        }),
      ),
      200,
    );
    expect(full.shedRequests, 1);
    // The rest of the API is shed as any request.
    final channels = await (await client.getUrl(
      Uri.parse('http://127.0.0.1:${full.port}/apps/$appId/channels'),
    )).close();
    expect(channels.statusCode, 503);
    await channels.drain<void>();

    gate.complete();
    await (await held).drain<void>();
  });

  group('ServeOptions.fromEnv', () {
    ServeOptions from(Map<String, String> values) =>
        ServeOptions.fromEnv(Env.fromMap(values));

    test('reads HTTP_MAX_IN_FLIGHT, 0 or unset meaning no limit', () {
      expect(from(const {}).maxInFlight, isNull);
      expect(from(const {'HTTP_MAX_IN_FLIGHT': '0'}).maxInFlight, isNull);
      expect(from(const {'HTTP_MAX_IN_FLIGHT': '256'}).maxInFlight, 256);
      expect(from(const {'HTTP_MAX_IN_FLIGHT': '10'}).maxInFlight, 10);
    });

    test('refuses a negative HTTP_MAX_IN_FLIGHT', () {
      expect(
        () => from(const {'HTTP_MAX_IN_FLIGHT': '-1'}),
        throwsArgumentError,
      );
    });

    test('an explicit argument wins over the environment', () {
      final options = ServeOptions.fromEnv(
        Env.fromMap(const {'HTTP_MAX_IN_FLIGHT': '256'}),
        maxInFlight: 8,
      );
      expect(options.maxInFlight, 8);
    });

    test('reads HTTP_MAX_QUEUE_DELAY as a duration, 0 meaning off', () {
      expect(from(const {'APP_ENV': 'local'}).maxQueueDelay, isNull);
      expect(from(const {'HTTP_MAX_QUEUE_DELAY': '0s'}).maxQueueDelay, isNull);
      expect(
        from(const {'HTTP_MAX_QUEUE_DELAY': '250ms'}).maxQueueDelay,
        const Duration(milliseconds: 250),
      );
      expect(
        ServeOptions.fromEnv(
          Env.fromMap(const {'HTTP_MAX_QUEUE_DELAY': '250ms'}),
          maxQueueDelay: Duration.zero,
        ).maxQueueDelay,
        isNull,
        reason: 'zero on the command line turns the .env limit off',
      );
    });

    test('HTTP_MAX_QUEUE_DELAY defaults to 500 ms in production', () {
      expect(ServeOptions.defaultMaxQueueDelay, Duration(milliseconds: 500));
      // APP_ENV defaults to production, as AppConfig reads it.
      expect(from(const {}).maxQueueDelay, ServeOptions.defaultMaxQueueDelay);
      for (final environment in ['production', '']) {
        expect(
          from({'APP_ENV': environment}).maxQueueDelay,
          ServeOptions.defaultMaxQueueDelay,
          reason: 'APP_ENV=$environment',
        );
      }
      expect(
        from(const {'APP_ENV': 'production', 'HTTP_MAX_QUEUE_DELAY': ' '})
            .maxQueueDelay,
        ServeOptions.defaultMaxQueueDelay,
        reason: 'an empty value is an unset one',
      );
    });

    test('no default outside production', () {
      for (final environment in ['local', 'testing', 'staging']) {
        expect(
          from({'APP_ENV': environment}).maxQueueDelay,
          isNull,
          reason: 'APP_ENV=$environment',
        );
      }
    });

    test('0 or off turns the production default off', () {
      for (final value in ['0', '0ms', '0s', 'off', 'OFF', ' Off ']) {
        expect(
          from({'APP_ENV': 'production', 'HTTP_MAX_QUEUE_DELAY': value})
              .maxQueueDelay,
          isNull,
          reason: 'HTTP_MAX_QUEUE_DELAY=$value',
        );
      }
    });

    test('an explicit value wins over the default, in every environment', () {
      expect(
        from(const {'APP_ENV': 'production', 'HTTP_MAX_QUEUE_DELAY': '2s'})
            .maxQueueDelay,
        const Duration(seconds: 2),
      );
      expect(
        from(const {'APP_ENV': 'production', 'HTTP_MAX_QUEUE_DELAY': '50ms'})
            .maxQueueDelay,
        const Duration(milliseconds: 50),
      );
      expect(
        from(const {'APP_ENV': 'local', 'HTTP_MAX_QUEUE_DELAY': '200ms'})
            .maxQueueDelay,
        const Duration(milliseconds: 200),
      );
      final production = Env.fromMap(const {'APP_ENV': 'production'});
      expect(
        ServeOptions.fromEnv(
          production,
          maxQueueDelay: const Duration(seconds: 1),
        ).maxQueueDelay,
        const Duration(seconds: 1),
      );
      expect(
        ServeOptions.fromEnv(
          production,
          maxQueueDelay: Duration.zero,
        ).maxQueueDelay,
        isNull,
        reason: 'zero on the command line turns the default off',
      );
    });

    test('the default does not touch HTTP_MAX_IN_FLIGHT', () {
      expect(from(const {'APP_ENV': 'production'}).maxInFlight, isNull);
    });

    test('parseMaxQueueDelay reads what HTTP_MAX_QUEUE_DELAY takes', () {
      expect(ServeOptions.parseMaxQueueDelay('off'), isNull);
      expect(ServeOptions.parseMaxQueueDelay('0'), isNull);
      expect(
        ServeOptions.parseMaxQueueDelay('750ms'),
        const Duration(milliseconds: 750),
      );
      expect(
        () => ServeOptions.parseMaxQueueDelay('fast'),
        throwsA(isA<EnvException>()),
      );
      expect(
        () => ServeOptions.parseMaxQueueDelay(''),
        throwsA(isA<EnvException>()),
      );
    });
  });

  test('never refuses /metrics when it is served', () async {
    final metered = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'METRICS_ENABLED': 'true',
          'METRICS_PATH': '/internal/metrics',
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
            });
            router.get('/fast', (request) => 'ok');
          },
        )
        .create();
    await metered.boot();
    addTearDown(metered.shutdown);
    final full = ServerEngine(
      metered,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: 1,
      ),
      kernel: metered.kernel,
      logger: Logger(handlers: [log]),
    );
    await full.start();
    addTearDown(full.stop);
    Future<HttpClientResponse> getFull(String path) async =>
        (await client.getUrl(Uri.parse('http://127.0.0.1:${full.port}$path')))
            .close();

    final held = getFull('/block');
    await waitFor(() => full.inFlight == 1);
    final refused = await getFull('/fast');
    expect(refused.statusCode, 503);
    await refused.drain<void>();
    for (final path in ['/internal/metrics', '/up', '/up/ready']) {
      final response = await getFull(path);
      expect(response.statusCode, 200, reason: path);
      await response.drain<void>();
    }
    expect(full.shedRequests, 1);

    gate.complete();
    await (await held).drain<void>();
  });

  group('the production default', () {
    late Application served;
    late ServerEngine defaulted;
    late MemoryHandler records;

    setUp(() async {
      served = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'METRICS_ENABLED': 'true',
          })
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/fast', (request) => 'ok');
              router.get('/hold', (request) async {
                await gate.future;
                return 'held';
              });
              // 100 ms of synchronous work a request.
              router.get('/spin', (request) {
                final spun = Stopwatch()..start();
                while (spun.elapsed < const Duration(milliseconds: 100)) {}
                return 'spun';
              });
            },
          )
          .create();
      await served.boot();
      addTearDown(served.shutdown);
      records = MemoryHandler();
      // What `serve` reads in production when nothing sets the limit.
      final fromEnv = ServeOptions.fromEnv(
        Env.fromMap(const {'APP_ENV': 'production'}),
      );
      defaulted = ServerEngine(
        served,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          maxQueueDelay: fromEnv.maxQueueDelay,
        ),
        kernel: served.kernel,
        logger: Logger(handlers: [records]),
        onShed: served.container.make<AppMetrics>().recordShed,
      );
      await defaulted.start();
      addTearDown(defaulted.stop);
    });

    Future<HttpClientResponse> getDefaulted(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${defaulted.port}$path'),
      );
      return request.close();
    }

    test('sheds with 503 and Retry-After once the loop is behind', () async {
      if (dartIoOnly(
            'the native engine does not report the connections it accepted',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      // The loop is put behind here, by blocking it once the requests are
      // sent, and not by a flood of slow requests: dart:io accepts a burst
      // of connections a few at a time, a batch a turn of the loop, so
      // twelve requests of 100 ms sent at once can reach the engine with a
      // lag tick after every four, the loop never 500 ms behind while the
      // last of them waited more than a second.
      //
      // A request held in flight keeps the lag timer running, however long
      // the steps below take on a slow runner.
      final held = getDefaulted('/hold');
      await waitFor(() => defaulted.inFlight == 1);
      expect(defaulted.lagTimerActive, isTrue);
      // Three connections the engine has accepted, each sending a request.
      final accepted = defaulted.acceptedConnections;
      final sockets = <RawSocket>[
        for (var i = 0; i < 3; i++)
          await RawSocket.connect('127.0.0.1', defaulted.port!),
      ];
      addTearDown(() async {
        for (final socket in sockets) {
          await socket.close();
        }
      });
      await waitFor(() => defaulted.acceptedConnections == accepted + 3);
      final replies = [
        for (final socket in sockets)
          () {
            final all = <int>[];
            final done = Completer<List<int>>();
            socket.listen((event) {
              if (event == RawSocketEvent.read) {
                all.addAll(socket.read() ?? const <int>[]);
              } else if (event == RawSocketEvent.readClosed) {
                done.complete(all);
              }
            });
            return done.future;
          }(),
      ];
      // Written synchronously, with no turn of the loop between the first
      // write and the end of the block: in a turn the engine could read a
      // request and serve it before the loop is behind. Socket.flush gives
      // one on Windows, where it waits for the write to complete.
      final bytes = utf8.encode(
        'GET /fast HTTP/1.1\r\nHost: 127.0.0.1\r\n'
        'Connection: close\r\n\r\n',
      );
      for (final socket in sockets) {
        expect(socket.write(bytes), bytes.length);
      }
      // 6.4 s of synchronous work with the three requests sent: once it
      // ends, the lag tick that fell due during it and the three requests
      // are queued, in an order no test can count on. Each request reads
      // more than a burst may take (1.5 s) either way. Ahead of the tick,
      // the tick is 6.4 s overdue; behind it, the tick ran 6.4 s late, which
      // weighs a quarter in the moving average (1.6 s), and the next tick
      // runs behind the requests that arrived during the block.
      sleep(const Duration(milliseconds: 6400));

      for (final reply in replies) {
        final text = utf8.decode(await reply);
        final split = text.indexOf('\r\n\r\n');
        final head = text.substring(0, split).split('\r\n');
        final headers = {
          for (final line in head.skip(1))
            line.substring(0, line.indexOf(':')).toLowerCase(): line
                .substring(line.indexOf(':') + 1)
                .trim(),
        };
        expect(head.first, startsWith('HTTP/1.1 503 '), reason: text);
        expect(headers['retry-after'], anyOf('1', '2', '3'));
        expect(headers['content-type'], startsWith('application/json'));
        final body = text.substring(split + 4);
        expect(headers['content-length'], '${body.length}');
        expect(jsonDecode(body), {'message': 'Service Unavailable'});
      }
      expect(defaulted.shedRequests, 3);

      // The request admitted before the loop fell behind is served.
      gate.complete();
      final response = await held;
      expect(response.statusCode, 200, reason: 'the first are served');
      await response.drain<void>();

      final warning = records.records.firstWhere(
        (r) => r.message.contains('Load shedding'),
      );
      expect(warning.message, contains('HTTP_MAX_QUEUE_DELAY=500ms'));
      expect(
        served.container.make<AppMetrics>().registry.render(),
        matches(RegExp(r'http_requests_shed_total{worker="[^"]+"} [1-9]')),
      );
    });

    test(
      'a burst that keeps the loop under 500 ms behind is not shed',
      () async {
        await waitFor(
          () => defaulted.queueDelay < const Duration(milliseconds: 100),
        );
        // Three requests of 100 ms at once: the last waits 200 ms.
        final burst = [for (var i = 0; i < 3; i++) getDefaulted('/spin')];
        for (final response in await Future.wait(burst)) {
          expect(response.statusCode, 200);
          await response.drain<void>();
        }
        expect(defaulted.shedRequests, 0);
      },
    );
  });
}
