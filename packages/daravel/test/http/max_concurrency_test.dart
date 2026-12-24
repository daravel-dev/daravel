import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// `HTTP_MAX_CONCURRENCY`: a worker runs the handlers of at most that many
/// requests at once. The others wait their turn in arrival order, holding
/// nothing but the request, and count as in flight while they wait.
void main() {
  late Application app;
  late ServerEngine engine;
  late HttpClient client;
  late MemoryHandler log;

  /// The names of the `/hold/{name}` requests whose handler has started,
  /// in that order, and what each of them waits for.
  late List<String> started;
  late Map<String, Completer<void>> holds;
  late StreamController<List<int>> body;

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

  void release(String name) => holds[name]!.complete();

  Future<void> serve(
    ServeOptions options, {
    FutureOr<void> Function(Request request)? prepare,
  }) async {
    engine = ServerEngine(
      app,
      options,
      kernel: app.kernel,
      prepare: prepare,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() {
      for (final hold in holds.values) {
        if (!hold.isCompleted) {
          hold.complete();
        }
      }
      if (!body.isClosed) {
        unawaited(body.close());
      }
      return engine.stop();
    });
  }

  setUp(() async {
    started = <String>[];
    holds = <String, Completer<void>>{};
    body = StreamController<List<int>>();
    app = Application.configure(basePath: Directory.systemTemp.path)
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
              return name;
            });
            router.get('/fast', (request) => 'ok');
            router.get('/fail', (request) => throw StateError('broken'));
            router.get(
              '/stream',
              (request) =>
                  Response.stream(body.stream, contentType: 'text/plain'),
            );
            router.ws('/socket', (socket, request) async {
              await socket.first;
              await socket.close();
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  });

  const two = ServeOptions(
    host: '127.0.0.1',
    port: 0,
    handleSignals: false,
    maxConcurrency: 2,
  );
  const one = ServeOptions(
    host: '127.0.0.1',
    port: 0,
    handleSignals: false,
    maxConcurrency: 1,
  );

  test('runs the handlers of at most the limit at once, and the next one '
      'when a handler ends', () async {
    await serve(two);
    final a = get('/hold/a');
    final b = get('/hold/b');
    await waitFor(() => started.length == 2);
    final c = get('/hold/c');
    await waitFor(() => engine.inFlight == 3);

    expect(started, unorderedEquals(['a', 'b']));
    expect(engine.waitingRequests, 1);
    // Not started after a while either: it waits for a handler to end.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(started, hasLength(2));

    release('a');
    await waitFor(() => started.length == 3);
    expect(started.last, 'c');
    expect(engine.waitingRequests, 0);

    release('b');
    release('c');
    final answers = await Future.wait([a, b, c]);
    expect([for (final answer in answers) answer.statusCode], [200, 200, 200]);
    expect(await utf8.decodeStream(answers[2]), 'c');
    await answers[0].drain<void>();
    await answers[1].drain<void>();
    await waitFor(() => engine.inFlight == 0);
  });

  test('the limit holds after a turn was handed over', () async {
    await serve(two);
    final a = get('/hold/a');
    final b = get('/hold/b');
    await waitFor(() => started.length == 2);
    final c = get('/hold/c');
    await waitFor(() => engine.waitingRequests == 1);
    release('a');
    await waitFor(() => started.length == 3);

    final d = get('/hold/d');
    await waitFor(() => engine.waitingRequests == 1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(started, hasLength(3), reason: 'b and c hold the two turns');

    release('b');
    await waitFor(() => started.length == 4);
    release('c');
    release('d');
    for (final answer in await Future.wait([a, b, c, d])) {
      expect(answer.statusCode, 200);
      await answer.drain<void>();
    }
    await waitFor(() => engine.inFlight == 0);
  });

  test('a request the engine itself answers with 500 gives its turn back, '
      'at once or after it waited', () async {
    var breaks = true;
    await serve(
      one,
      prepare: (request) {
        if (breaks && request.path == '/fast') {
          throw StateError('prepare broke');
        }
      },
    );
    final direct = await get('/fast');
    expect(direct.statusCode, 500);
    await direct.drain<void>();

    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final waited = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);
    release('a');
    final answer = await waited;
    expect(answer.statusCode, 500);
    await answer.drain<void>();
    await (await held).drain<void>();

    breaks = false;
    final after = await get('/fast');
    expect(after.statusCode, 200);
    await after.drain<void>();
    await waitFor(() => engine.inFlight == 0);
    expect(engine.waitingRequests, 0);
  });

  test('a handler the request timeout cut off gives its turn back, while '
      'what it was doing goes on', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        requestTimeout: Duration(milliseconds: 200),
      ),
    );
    // Its handler still waits for `holds['a']`, which nothing completes.
    final cut = await get('/hold/a');
    expect(cut.statusCode, 503);
    await cut.drain<void>();

    final next = await get('/fast');
    expect(next.statusCode, 200);
    await next.drain<void>();
  });

  test('the queue delay is the wait of the first in line', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxQueueDelay: Duration(seconds: 30),
      ),
    );
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final first = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final second = get('/fast');
    await waitFor(() => engine.waitingRequests == 2);
    expect(
      engine.queueDelay,
      greaterThanOrEqualTo(const Duration(milliseconds: 300)),
    );

    release('a');
    for (final answer in await Future.wait([held, first, second])) {
      await answer.drain<void>();
    }
  });

  test('after the first in line got its turn the queue delay is the wait of '
      'the next, not the age of the line', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxQueueDelay: Duration(seconds: 30),
      ),
    );
    final a = get('/hold/a');
    await waitFor(() => started.length == 1);
    final b = get('/hold/b');
    await waitFor(() => engine.waitingRequests == 1);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final c = get('/hold/c');
    await waitFor(() => engine.waitingRequests == 2);
    expect(
      engine.queueDelay,
      greaterThanOrEqualTo(const Duration(milliseconds: 600)),
    );

    // c has waited 300 ms and b, which gets the turn, 900 ms: the delay is
    // c's wait, neither the age of the line nor the time since the turn
    // was handed over.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    release('a');
    await waitFor(() => started.length == 2);
    expect(
      engine.queueDelay,
      greaterThanOrEqualTo(const Duration(milliseconds: 300)),
    );
    expect(engine.queueDelay, lessThan(const Duration(milliseconds: 800)));

    release('b');
    await waitFor(() => started.length == 3);
    release('c');
    for (final answer in await Future.wait([a, b, c])) {
      await answer.drain<void>();
    }
  });

  test('without HTTP_MAX_QUEUE_DELAY the queue delay stays zero with a '
      'line', () async {
    await serve(one);
    final a = get('/hold/a');
    await waitFor(() => started.length == 1);
    final b = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(engine.queueDelay, Duration.zero);

    release('a');
    await (await a).drain<void>();
    await (await b).drain<void>();
  });

  test('a negative limit given to the constructor is no limit', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: -1,
      ),
    );
    final answers = [get('/hold/a'), get('/hold/b')];
    await waitFor(() => started.length == 2);
    expect(engine.waitingRequests, 0);
    release('a');
    release('b');
    for (final answer in await Future.wait(answers)) {
      await answer.drain<void>();
    }
  });

  test('during a drain a wait for the database left from before is not '
      'named as the cause', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxQueueDelay: Duration(milliseconds: 150),
        drainGrace: Duration(seconds: 3),
        shutdownTimeout: Duration(seconds: 10),
      ),
    );
    // A connection kept alive, for the requests sent during the drain.
    final spare = HttpClient();
    addTearDown(() => spare.close(force: true));
    Future<HttpClientResponse> spared(String path) async {
      final request = await spare.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}$path'),
      );
      return request.close();
    }

    final warm = await spared('/fast');
    expect(warm.statusCode, 200);
    await warm.drain<void>();

    final a = get('/hold/a');
    await waitFor(() => started.length == 1);
    final b = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);

    // A standing wait for a connection of 5 s, kept up past the second in
    // which the warning is written once: larger than any wait for a handler
    // here.
    Future<void> poolWaits(Duration during) async {
      final watch = Stopwatch()..start();
      while (watch.elapsed < during) {
        engine
          ..recordPoolWait(const Duration(seconds: 5))
          ..recordPoolWait(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    // Until the standing wait shows: two intervals in a row that held
    // waits, however late a tick runs.
    final trying = Stopwatch()..start();
    while (engine.queueDelay < const Duration(seconds: 5) &&
        trying.elapsed < const Duration(seconds: 3)) {
      await poolWaits(const Duration(milliseconds: 20));
    }
    expect(engine.queueDelay, greaterThanOrEqualTo(const Duration(seconds: 5)));
    final first = await spared('/fast');
    expect(first.statusCode, 503);
    await first.drain<void>();
    expect(
      log.records.lastWhere((r) => r.message.contains('Load shedding')).message,
      contains('for a database connection'),
    );

    await poolWaits(const Duration(milliseconds: 1100));
    final stopped = engine.stop();
    // Nobody waits for the database any more; the line is still there.
    await waitFor(() => engine.queueDelay < const Duration(seconds: 5));
    expect(engine.queueDelay, greaterThan(const Duration(milliseconds: 150)));
    final second = await spared('/fast');
    expect(second.statusCode, 503);
    await second.drain<void>();
    expect(
      log.records.lastWhere((r) => r.message.contains('Load shedding')).message,
      contains('for a handler'),
    );

    release('a');
    await (await a).drain<void>();
    await (await b).drain<void>();
    await stopped;
  });

  test('the requests that wait start in the order they arrived', () async {
    await serve(one);
    final answers = <Future<HttpClientResponse>>[get('/hold/a')];
    await waitFor(() => started.length == 1);
    for (final (index, name) in ['b', 'c', 'd'].indexed) {
      answers.add(get('/hold/$name'));
      await waitFor(() => engine.waitingRequests == index + 1);
    }

    for (final name in ['a', 'b', 'c', 'd']) {
      await waitFor(() => holds.containsKey(name));
      release(name);
    }
    for (final answer in await Future.wait(answers)) {
      expect(answer.statusCode, 200);
      await answer.drain<void>();
    }
    expect(started, ['a', 'b', 'c', 'd']);
  });

  test('a handler that throws gives its slot to the next request', () async {
    await serve(one);
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final failing = get('/fail');
    final after = get('/fast');
    await waitFor(() => engine.waitingRequests == 2);

    release('a');
    expect((await failing).statusCode, 500);
    expect((await after).statusCode, 200);
    await (await held).drain<void>();
    await waitFor(() => engine.inFlight == 0);
    expect(engine.waitingRequests, 0);
  });

  test('the health probes do not wait', () async {
    await serve(one);
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final waiting = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);

    final probe = await get('/up');
    expect(probe.statusCode, 200);
    await probe.drain<void>();
    expect(engine.waitingRequests, 1, reason: 'the handler is still held');

    release('a');
    await (await held).drain<void>();
    await (await waiting).drain<void>();
  });

  test('/metrics and the readiness probe do not wait', () async {
    final hold = Completer<void>();
    final metered = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'METRICS_ENABLED': 'true',
          'METRICS_PATH': '/internal/metrics',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await hold.future;
              return 'released';
            });
            router.get('/fast', (request) => 'ok');
          },
        )
        .create();
    await metered.boot();
    addTearDown(metered.shutdown);
    final limited = ServerEngine(
      metered,
      one,
      kernel: metered.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await limited.start();
    addTearDown(limited.stop);
    Future<HttpClientResponse> getLimited(String path) async =>
        (await client.getUrl(
          Uri.parse('http://127.0.0.1:${limited.port}$path'),
        )).close();

    final held = getLimited('/block');
    await waitFor(() => limited.inFlight == 1);
    final waiting = getLimited('/fast');
    await waitFor(() => limited.waitingRequests == 1);
    for (final path in ['/internal/metrics', '/up', '/up/ready']) {
      final response = await getLimited(path);
      expect(response.statusCode, 200, reason: path);
      await response.drain<void>();
    }
    expect(limited.waitingRequests, 1);

    hold.complete();
    await (await held).drain<void>();
    await (await waiting).drain<void>();
  });

  test('a broadcast being published does not wait', () async {
    const appId = '1001';
    const key = 'gate-key';
    const secret = 'gate-secret';
    final hold = Completer<void>();
    final reverb = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'REVERB_APP_ID': appId,
          'REVERB_APP_KEY': key,
          'REVERB_APP_SECRET': secret,
        })
        .withLogLevel(LogLevel.critical)
        .withBroadcasting()
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await hold.future;
              return 'released';
            });
            router.get('/fast', (request) => 'ok');
          },
        )
        .create();
    await reverb.boot();
    addTearDown(reverb.shutdown);
    final limited = ServerEngine(
      reverb,
      one,
      kernel: reverb.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await limited.start();
    addTearDown(limited.stop);

    final held = (await client.getUrl(
      Uri.parse('http://127.0.0.1:${limited.port}/block'),
    )).close();
    await waitFor(() => limited.inFlight == 1);
    final waiting = (await client.getUrl(
      Uri.parse('http://127.0.0.1:${limited.port}/fast'),
    )).close();
    await waitFor(() => limited.waitingRequests == 1);

    // A signed `POST`, as another server's `BroadcastManager` sends it.
    const path = '/apps/$appId/events';
    final body = jsonEncode({
      'name': 'shipped',
      'data': '{}',
      'channels': ['orders'],
    });
    final request = await client.postUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: limited.port,
        path: path,
        queryParameters: PusherSignature.signRequest(
          key: key,
          secret: secret,
          method: 'POST',
          path: path,
          body: body,
        ),
      ),
    );
    request.headers.contentType = ContentType.json;
    request.write(body);
    final published = await request.close();
    expect(published.statusCode, 200);
    await published.drain<void>();
    expect(limited.waitingRequests, 1);

    hold.complete();
    await (await held).drain<void>();
    await (await waiting).drain<void>();
  });

  test('an open WebSocket holds a socket, not a handler', () async {
    if (dartIoOnly('relic_native does not serve WebSockets') case final why?) {
      markTestSkipped(why);
      return;
    }
    await serve(one);
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${engine.port}/socket',
    );
    addTearDown(() => socket.close());
    await waitFor(() => engine.openWebSockets == 1);

    final answer = await get('/fast');
    expect(answer.statusCode, 200);
    await answer.drain<void>();

    socket.add('bye');
    await socket.drain<void>();
    await waitFor(() => engine.openWebSockets == 0);
  });

  test('a response still being written holds no handler', () async {
    await serve(one);
    // The headers of a streamed response leave with its first bytes.
    body.add(utf8.encode('start, '));
    final streamed = await get('/stream');
    expect(streamed.statusCode, 200);

    final answer = await get('/fast');
    expect(answer.statusCode, 200);
    await answer.drain<void>();

    body.add(utf8.encode('end'));
    await body.close();
    expect(await utf8.decodeStream(streamed), 'start, end');
  });

  test('a request that waits counts as in flight: HTTP_MAX_IN_FLIGHT '
      'refuses the ones beyond it', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxInFlight: 2,
      ),
    );
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final waiting = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);
    expect(engine.inFlight, 2);

    final refused = await get('/fast');
    expect(refused.statusCode, 503);
    await refused.drain<void>();
    expect(engine.shedRequests, 1);

    release('a');
    await (await held).drain<void>();
    expect((await waiting).statusCode, 200);
  });

  test('requests are refused once the first in line has waited longer than '
      'HTTP_MAX_QUEUE_DELAY, and taken again when the line is gone', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxQueueDelay: Duration(milliseconds: 200),
      ),
    );
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final waiting = get('/fast');
    await waitFor(() => engine.waitingRequests == 1);

    // Within the delay a second request joins the line.
    final second = get('/fast');
    await waitFor(() => engine.waitingRequests == 2);

    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(engine.queueDelay, greaterThan(const Duration(milliseconds: 200)));
    final refused = await get('/fast');
    expect(refused.statusCode, 503);
    await refused.drain<void>();
    final warning = log.records.lastWhere(
      (r) => r.message.contains('Load shedding'),
    );
    expect(warning.message, contains('for a handler'));
    expect(warning.message, contains('HTTP_MAX_CONCURRENCY=1'));
    expect(warning.message, contains('HTTP_MAX_QUEUE_DELAY=200ms'));

    release('a');
    await (await held).drain<void>();
    expect((await waiting).statusCode, 200);
    expect((await second).statusCode, 200);
    await waitFor(() => engine.inFlight == 0);
    expect(engine.queueDelay, lessThan(const Duration(milliseconds: 200)));
    final again = await get('/fast');
    expect(again.statusCode, 200);
    await again.drain<void>();
  });

  test('a WebSocket handshake that has waited too long when the server stops '
      'is refused as any other request: its route does not run without a '
      'turn', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 1,
        maxQueueDelay: Duration(seconds: 1),
      ),
    );
    final held = get('/hold/a');
    await waitFor(() => started.length == 1);
    final asked = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/hold/ws'),
    );
    asked.headers
      ..set('connection', 'Upgrade')
      ..set('upgrade', 'websocket')
      ..set('sec-websocket-key', 'dGhlIHNhbXBsZSBub25jZQ==')
      ..set('sec-websocket-version', '13');
    final handshake = asked.close();
    await waitFor(() => engine.waitingRequests == 1);
    // Refusals that leave the line no room.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    for (var n = 0; n < 3; n++) {
      final refused = await get('/fast');
      expect(refused.statusCode, 503);
      await refused.drain<void>();
    }
    final stopping = engine.stop();
    final answer = await handshake;
    expect(answer.statusCode, 503);
    await answer.drain<void>();
    expect(started, ['a']);
    release('a');
    await (await held).drain<void>();
    await stopping;
  });

  test('without a limit every handler starts at once', () async {
    await serve(
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
    );
    final answers = [get('/hold/a'), get('/hold/b'), get('/hold/c')];
    await waitFor(() => started.length == 3);
    expect(engine.waitingRequests, 0);
    for (final name in ['a', 'b', 'c']) {
      release(name);
    }
    for (final answer in await Future.wait(answers)) {
      await answer.drain<void>();
    }
  });

  test('a limit of 0 given to the constructor is no limit', () async {
    await serve(
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxConcurrency: 0,
      ),
    );
    final answers = [get('/hold/a'), get('/hold/b')];
    await waitFor(() => started.length == 2);
    expect(engine.waitingRequests, 0);
    release('a');
    release('b');
    for (final answer in await Future.wait(answers)) {
      await answer.drain<void>();
    }
  });

  group('Application.serveWith', () {
    for (final processes in [null, 2]) {
      test('refuses a negative maxConcurrency before the application is '
          'built, processes: $processes', () {
        expect(
          () => Application.serveWith(
            () => throw StateError('built'),
            maxConcurrency: -1,
            processes: processes,
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.name,
              'name',
              'maxConcurrency',
            ),
          ),
        );
      });
    }
  });

  group('ServeOptions.fromEnv', () {
    ServeOptions from(Map<String, String> values) =>
        ServeOptions.fromEnv(Env.fromMap(values));

    test('reads a number of HTTP_MAX_CONCURRENCY, 0 meaning no limit', () {
      expect(from(const {'HTTP_MAX_CONCURRENCY': '0'}).maxConcurrency, isNull);
      expect(from(const {'HTTP_MAX_CONCURRENCY': '0'}).concurrency, isNull);
      expect(from(const {'HTTP_MAX_CONCURRENCY': '16'}).maxConcurrency, 16);
      expect(from(const {'HTTP_MAX_CONCURRENCY': '16'}).concurrency, isNull);
    });

    test('unset or empty, the worker sets its limit, in every '
        'environment', () {
      for (final values in const [
        <String, String>{},
        {'APP_ENV': 'production'},
        {'APP_ENV': 'local'},
        {'HTTP_MAX_CONCURRENCY': ''},
        {'HTTP_MAX_CONCURRENCY': '  '},
      ]) {
        final options = from(values);
        expect(
          options.concurrency,
          const HandlerConcurrency.auto(),
          reason: '$values',
        );
        expect(options.maxConcurrency, isNull, reason: '$values');
      }
    });

    test('the constructor sets no limit', () {
      const options = ServeOptions();
      expect(options.concurrency, isNull);
      expect(options.maxConcurrency, isNull);
    });

    test('names every form when it can read none', () {
      for (final value in ['none', 'null', '16k', '1.5', 'automatic']) {
        expect(
          () => from({'HTTP_MAX_CONCURRENCY': value}),
          throwsA(
            isA<ArgumentError>()
                .having((e) => e.name, 'name', 'HTTP_MAX_CONCURRENCY')
                .having(
                  (e) => '${e.message}',
                  'message',
                  allOf(contains('0 or off'), contains('auto:MIN-MAX')),
                ),
          ),
          reason: value,
        );
      }
    });

    test('refuses a negative HTTP_MAX_CONCURRENCY', () {
      expect(
        () => from(const {'HTTP_MAX_CONCURRENCY': '-1'}),
        throwsArgumentError,
      );
    });

    test('refuses a negative argument', () {
      expect(
        () => ServeOptions.fromEnv(Env.fromMap(const {}), maxConcurrency: -1),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'maxConcurrency'),
        ),
      );
    });

    test('an explicit argument wins over the environment, 0 for no limit', () {
      final env = Env.fromMap(const {'HTTP_MAX_CONCURRENCY': '16'});
      expect(ServeOptions.fromEnv(env, maxConcurrency: 4).maxConcurrency, 4);
      expect(
        ServeOptions.fromEnv(env, maxConcurrency: 0).maxConcurrency,
        isNull,
      );
      final none = Env.fromMap(const {});
      expect(ServeOptions.fromEnv(none, maxConcurrency: 4).maxConcurrency, 4);
      expect(ServeOptions.fromEnv(none, maxConcurrency: 4).concurrency, isNull);
      expect(ServeOptions.fromEnv(none, maxConcurrency: 0).concurrency, isNull);
    });
  });
}
