import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a storm or a slow request leaves behind: nothing, once nobody is in
/// line. On real connections; door_loads_test.dart has the rule itself.
void main() {
  late ServerEngine engine;
  late HttpClient client;

  Future<void> serve(Duration maxQueueDelay) async {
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
        drainDelay: const Duration(seconds: 3),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    client = HttpClient();
    addTearDown(() => client.close(force: true));
  }

  Future<int> get(int ms) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}/wait/$ms'),
    );
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<void> quiet() async {
    while (engine.inFlight > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  test('a slow request with others behind it: whoever comes to a free handler '
      'afterwards is served', () async {
    await serve(const Duration(milliseconds: 30));
    final first = [get(200)];
    await Future<void>.delayed(const Duration(milliseconds: 20));
    first.addAll([get(0), get(0)]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // The first in line has waited longer than the limit.
    expect(await get(0), 503);
    expect(await Future.wait(first), [200, 200, 200]);
    await quiet();
    final answers = <int>[];
    for (var n = 0; n < 40; n++) {
      answers.add(await get(0));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(answers, everyElement(200));
  });

  /// Many times what the one handler can do, for 600 ms.
  Future<List<Future<int>>> storm({int ms = 5}) async {
    final storm = <Future<int>>[];
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < 600) {
      while (storm.length < clock.elapsedMilliseconds) {
        storm.add(get(ms));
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
      final burst = await Future.wait([for (var i = 0; i < 60; i++) get(1)]);
      expect(burst, everyElement(200));
    }
  });

  test('a storm that is over sends nobody out of the line', () async {
    await serve(const Duration(milliseconds: 100));
    expect(await Future.wait(await storm()), contains(503));
    await quiet();
    final slow = get(400);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final next = get(0);
    expect(await slow, 200);
    expect(await next, 200);
  });
}
