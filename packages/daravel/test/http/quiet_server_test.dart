import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// `HTTP_MAX_QUEUE_DELAY` is far above what a busy machine is late by
/// itself, and below the pauses of these tests: a pause that is taken for
/// lateness is seen.
const Duration _limit = Duration(milliseconds: 250);
const Duration _pause = Duration(milliseconds: 400);

/// More ticks than a quiet engine may need for one thing that happens, and
/// far fewer than the 200 of a second.
const int _few = 20;

/// The lag timer of an engine that has little to do. Its ticks are counted
/// in the zone the server listens in, not timed.
void main() {
  late ServerEngine engine;
  late HttpClient client;
  late Completer<void> gate;
  late StreamController<List<int>> events;
  var ticks = 0;
  var timers = 0;

  Future<void> serve({
    int? maxInFlight,
    HandlerConcurrency? concurrency,
  }) async {
    gate = Completer<void>();
    events = StreamController<List<int>>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/fast', (request) => 'ok')
              ..get('/hold', (request) async {
                await gate.future;
                return 'released';
              })
              ..get('/spin', (request) {
                _block(const Duration(milliseconds: 100));
                return 'spun';
              })
              ..get(
                '/events',
                (request) => Response.stream(
                  events.stream,
                  contentType: 'text/event-stream',
                ),
              );
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxQueueDelay: _limit,
        maxInFlight: maxInFlight,
        concurrency: concurrency,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    ticks = timers = 0;
    await runZoned(
      engine.start,
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, tick) {
          if (period != ServerEngine.lagTick) {
            return parent.createPeriodicTimer(zone, period, tick);
          }
          timers++;
          // Not the zone of a request, whose scope and errors are its own.
          expect(zone, same(engine.zone));
          return parent.createPeriodicTimer(zone, period, (timer) {
            ticks++;
            tick(timer);
          });
        },
      ),
    );
    addTearDown(() async {
      if (!gate.isCompleted) {
        gate.complete();
      }
      await engine.stop(force: true);
      unawaited(events.close());
    });
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  }

  Future<HttpClientResponse> get(String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    return request.close();
  }

  Future<int> status(String path) async {
    final response = await get(path);
    await response.drain<void>();
    return response.statusCode;
  }

  Future<void> waitFor(bool Function() condition) async {
    final waited = Stopwatch()..start();
    while (!condition()) {
      if (waited.elapsed > const Duration(seconds: 5)) {
        fail('condition not met within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Opens `/events`, reads its first event and waits until the timer rests.
  Future<StreamSubscription<List<int>>> openStream() async {
    events.add(': hello\n\n'.codeUnits);
    final response = await get('/events');
    expect(response.statusCode, 200);
    final heard = Completer<void>();
    final reading = response.listen((_) {
      if (!heard.isCompleted) {
        heard.complete();
      }
    }, onError: (Object _) {});
    addTearDown(reading.cancel);
    await heard.future;
    await waitFor(() => !engine.lagTimerActive);
    expect(engine.inFlight, 1);
    return reading;
  }

  for (final (name, concurrency) in [
    ('', null),
    (' with HTTP_MAX_CONCURRENCY=auto', const HandlerConcurrency.auto()),
  ]) {
    test('a lone request is followed by a few ticks$name', () async {
      await serve(concurrency: concurrency);
      expect(await status('/fast'), 200);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(ticks, inInclusiveRange(1, _few));
      expect(engine.lagTimerActive, isFalse);
    });
  }

  test('two requests with a pause between them are a few ticks each, and the '
      'pause is not taken for lateness', () async {
    await serve();
    expect(await status('/fast'), 200);
    await Future<void>.delayed(_pause);
    expect(ticks, inInclusiveRange(1, _few));
    expect(engine.queueDelay, Duration.zero);
    final before = ticks;
    expect(await status('/fast'), 200);
    expect(await status('/fast'), 200);
    await Future<void>.delayed(_pause);
    expect(ticks - before, inInclusiveRange(1, _few));
    expect(engine.shedRequests, 0);
  });

  test('requests one after another share a timer', () async {
    await serve();
    for (var n = 0; n < 200; n++) {
      expect(await status('/fast'), 200);
    }
    expect(timers, lessThan(20));
  });

  test('an event stream that is silent costs no ticks', () async {
    await serve();
    await openStream();
    final before = ticks;
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(ticks - before, 0);
    expect(engine.queueDelay, Duration.zero);
  });

  test('an event stream that writes now and then is a few ticks for each '
      'write', () async {
    await serve();
    await openStream();
    for (var n = 0; n < 4; n++) {
      final before = ticks;
      events.add('data: $n\n\n'.codeUnits);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(ticks - before, inInclusiveRange(1, _few), reason: 'write $n');
    }
    expect(engine.lagTimerActive, isFalse);
    // Nor does it count any more once it has ended.
    await events.close();
    await waitFor(() => engine.inFlight == 0);
    expect(await status('/fast'), 200);
    await waitFor(() => !engine.lagTimerActive);
  });

  test('a stream that keeps writing is work: the loop is measured', () async {
    await serve();
    await openStream();
    // One write is some 20 ms of it: looked for every so often it can be missed.
    final waited = Stopwatch()..start();
    do {
      events.add('data: 1\n\n'.codeUnits);
      await Future<void>.delayed(Duration.zero);
    } while (!engine.lagTimerActive &&
        waited.elapsed < const Duration(seconds: 5));
    expect(engine.lagTimerActive, isTrue);
    _block(_limit * 2);
    expect(engine.queueDelay, greaterThan(_limit));
    expect(await status('/fast'), anyOf(200, 503));
  });

  test('a silent stream changes nothing for the requests beside it', () async {
    await serve();
    await openStream();
    final held = status('/hold');
    await waitFor(() => engine.inFlight == 2);
    final before = ticks;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(engine.lagTimerActive, isTrue, reason: 'a handler is at work');
    expect(ticks - before, greaterThan(_few));
    _block(_limit * 2);
    expect(engine.queueDelay, greaterThan(_limit));
    gate.complete();
    expect(await held, 200);
    await waitFor(() => !engine.lagTimerActive);
    expect(engine.inFlight, 1);
    expect(await status('/fast'), 200);
  });

  test('a loop blocked while the timer rests refuses nobody', () async {
    await serve();
    expect(await status('/fast'), 200);
    await waitFor(() => !engine.lagTimerActive);
    _block(_limit * 2);
    expect(engine.queueDelay, Duration.zero);
    expect(await status('/fast'), 200);
    expect(engine.shedRequests, 0);
  });

  test('the timer does not rest while the loop is behind', () async {
    await serve();
    final held = status('/hold');
    await waitFor(() => engine.inFlight == 1);
    gate.complete();
    expect(await held, 200);
    // Nothing is in flight any more, or about to be so. Each of the turns
    // that follow is late, and less than lagIdleStop goes by.
    expect(engine.lagTimerActive, isTrue);
    for (var n = 0; n < 2; n++) {
      _block(_limit + const Duration(milliseconds: 50));
      expect(engine.queueDelay, greaterThan(_limit));
      await Future<void>.delayed(Duration.zero);
      expect(engine.lagTimerActive, isTrue, reason: 'turn $n');
    }
    await waitFor(() => !engine.lagTimerActive);
  });

  test('a burst of synchronous requests after a pause is refused as far as '
      'the loop is behind', () async {
    if (dartIoOnly(
          'the native engine hands over the requests it read in one go together, so a burst is admitted before the first of them has run',
        )
        case final why?) {
      markTestSkipped(why);
      return;
    }
    await serve();
    expect(await status('/fast'), 200);
    await waitFor(() => !engine.lagTimerActive);
    final statuses = await Future.wait([
      for (var n = 0; n < 12; n++) status('/spin'),
    ]);
    expect(statuses, contains(200));
    expect(statuses, contains(503));
  });

  test('a request refused for the streams in flight is a storm like any '
      'other', () async {
    await serve(maxInFlight: 1);
    await openStream();
    expect(await status('/fast'), 503);
    expect(engine.lagTimerActive, isTrue);
    await waitFor(() => !engine.lagTimerActive);
  });

  test('waits for a database connection count while only a stream is in '
      'flight', () async {
    await serve();
    await openStream();
    engine.recordPoolWait(const Duration(milliseconds: 1));
    expect(engine.lagTimerActive, isFalse, reason: 'nobody waits');
    final trying = Stopwatch()..start();
    while (engine.queueDelay < const Duration(seconds: 5) &&
        trying.elapsed < const Duration(seconds: 3)) {
      engine.recordPoolWait(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(engine.queueDelay, const Duration(seconds: 5));
    // For as long as they wait: what was measured is not dropped in between.
    final before = timers;
    final waiting = Stopwatch()..start();
    while (waiting.elapsed <
        ServerEngine.lagIdleStop + const Duration(milliseconds: 300)) {
      engine.recordPoolWait(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(timers, before);
    expect(await status('/fast'), 503);
    // It is over once no query waits, and refuses nobody after a rest.
    await waitFor(() => !engine.lagTimerActive);
    expect(await status('/fast'), 200);
  });
}

void _block(Duration time) {
  final blocked = Stopwatch()..start();
  while (blocked.elapsed < time) {}
}
