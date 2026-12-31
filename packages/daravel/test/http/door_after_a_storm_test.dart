import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a storm or a slow request leaves behind: nothing, once nobody is in
/// line. On real connections; door_loads_test.dart has the rule itself.
void main() {
  late ServerEngine engine;
  late HttpClient client;

  /// What a request for `/held` waits for.
  late Completer<void> held;

  late int limitMs;

  /// The longest that the machine has held this isolate up, server and clients
  /// alike, since it was set to zero, in ms.
  late int stood;

  Future<void> serve(Duration maxQueueDelay) async {
    limitMs = maxQueueDelay.inMilliseconds;
    held = Completer<void>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/wait/{ms}', (request) async {
              final ms = int.parse(request.param('ms')!);
              if (ms > 0) {
                await Future<void>.delayed(Duration(milliseconds: ms));
              }
              return 'done';
            });
            router.get('/held', (_) async {
              await held.future;
              return 'done';
            });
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
        maxQueueDelay: maxQueueDelay,
        maxConcurrency: 1,
        // Until the test is over, however long the machine takes for what is
        // asked during a stop: its end is a stop by force.
        shutdownTimeout: const Duration(hours: 1),
        drainDelay: const Duration(minutes: 30),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    client = HttpClient();
    addTearDown(() => client.close(force: true));
    final clock = Stopwatch()..start();
    var last = stood = 0;
    final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = clock.elapsedMilliseconds;
      stood = max(stood, now - last - 5);
      last = now;
    });
    addTearDown(watch.cancel);
  }

  Future<int> ask(String path) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<int> get(int ms) => ask('/wait/$ms');

  /// Expects that [ask] is served. A worker that stood still for longer than
  /// its limit refuses, as it should: then it is asked once more.
  Future<void> served(Future<List<int>> Function() ask) async {
    while (true) {
      stood = 0;
      final answers = await ask();
      if (stood < limitMs ~/ 2 || answers.every((status) => status == 200)) {
        expect(answers, everyElement(200));
        return;
      }
    }
  }

  Future<void> inFlight(int count) async {
    final clock = Stopwatch()..start();
    while (engine.inFlight != count) {
      if (clock.elapsed > const Duration(seconds: 10)) {
        fail('${engine.inFlight} in flight, not $count');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> quiet() async {
    while (engine.inFlight > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  test('a slow request with one behind it: whoever comes to a free handler '
      'afterwards is served', () async {
    await serve(const Duration(milliseconds: 30));
    // Held until the 503 is there: a handler that took 200 ms was free again
    // by then on a busy machine, and the request was served.
    final first = [ask('/held')];
    await inFlight(1);
    // Only one: a second that a busy machine held up for longer than the limit
    // was refused, as it should be, and never in flight.
    first.add(get(0));
    await inFlight(2);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // The first in line has waited longer than the limit.
    expect(await get(0), 503);
    held.complete();
    expect(await Future.wait(first), [200, 200]);
    await quiet();
    for (var n = 0; n < 40; n++) {
      await served(() async => [await get(0)]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });

  /// Many times what the one handler can do, for 600 ms.
  Future<List<Future<int>>> storm({int ms = 5}) async {
    final storm = <Future<int>>[];
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < 600) {
      while (storm.length < clock.elapsedMilliseconds) {
        // When the machine holds the server up, the system itself refuses
        // some: Windows lets 200 wait for it.
        storm.add(get(ms).onError<SocketException>((_, _) => 0));
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    return storm;
  }

  test('a stop in a storm: once the line is empty, nobody is refused for it '
      'while new requests are still taken', () async {
    await serve(const Duration(milliseconds: 300));
    final requests = await storm(ms: 20);
    unawaited(engine.stop());
    expect(await Future.wait(requests), contains(503));
    await quiet();
    for (var n = 0; n < 5; n++) {
      final clock = Stopwatch();
      late List<int> answers;
      do {
        // All are here before the first is done: of who came one after the
        // other a slow machine made a storm.
        held = Completer<void>();
        final before = engine.shedRequests;
        final asked = [ask('/held')];
        // Before any other, which would be done with before the last is here.
        await inFlight(1);
        clock
          ..reset()
          ..start();
        asked.addAll([for (var i = 0; i < 59; i++) get(1)]);
        while (engine.inFlight + engine.shedRequests - before < 60) {
          if (clock.elapsed > const Duration(seconds: 10)) {
            fail('${engine.inFlight} in flight, not 60');
          }
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        clock.stop();
        held.complete();
        answers = await Future.wait(asked);
        // Or the first had waited for too long when the last came.
      } while (clock.elapsedMilliseconds > limitMs);
      expect(answers, everyElement(200));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a storm that is over sends nobody out of the line', () async {
    await serve(const Duration(milliseconds: 100));
    expect(await Future.wait(await storm()), contains(503));
    await quiet();
    await served(() async {
      final slow = get(400);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return Future.wait([slow, get(0)]);
    });
  });
}
