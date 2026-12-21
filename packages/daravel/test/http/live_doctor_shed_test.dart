import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

const String _token = 'a-live-doctor-token-of-forty-characters!';

/// Load shedding lets through to the live doctor's endpoint (#448) only a
/// request the endpoint answers: straight from this machine, for this
/// machine, through no proxy. Any other request for the path is refused
/// as the others are, so an overloaded server does not tell from
/// elsewhere whether the doctor is on.
void main() {
  late Application app;
  late ServerEngine engine;
  late Completer<void> gate;
  late HttpClient client;

  Future<void> serve({required bool doctor, bool gated = false}) async {
    gate = Completer<void>();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          if (doctor) 'DOCTOR_LIVE_TOKEN': _token,
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
            });
          },
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        maxInFlight: gated ? null : 1,
        maxConcurrency: gated ? 1 : null,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await engine.start();
    client = HttpClient();
  }

  tearDown(() async {
    if (!gate.isCompleted) {
      gate.complete();
    }
    client.close(force: true);
    await engine.stop();
    await app.shutdown();
  });

  Future<int> get(String path, [Map<String, String> headers = const {}]) async {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${engine.port}$path'),
    );
    headers.forEach(request.headers.set);
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  /// Fills the one slot with a request that waits.
  Future<Future<int>> fill() async {
    final blocked = get('/block');
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (engine.inFlight < 1 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(engine.inFlight, 1);
    return blocked;
  }

  const bearer = {'authorization': 'Bearer $_token'};
  const path = LiveDoctorConfig.path;

  test('a request straight from this machine is answered while the server '
      'sheds', () async {
    await serve(doctor: true);
    final blocked = await fill();
    expect(await get(path, bearer), 200);
    // Without the token it is still the endpoint's to answer: a 401.
    expect(await get(path), 401);
    gate.complete();
    expect(await blocked, 200);
  });

  test('through a proxy or for another host it is shed as any request '
      'is', () async {
    await serve(doctor: true);
    final blocked = await fill();
    for (final headers in <Map<String, String>>[
      {...bearer, 'x-forwarded-for': '203.0.113.9'},
      {...bearer, 'forwarded': 'for=203.0.113.9'},
      {...bearer, 'host': 'app.example.com'},
      {'x-real-ip': '203.0.113.9'},
    ]) {
      expect(await get(path, headers), 503, reason: '$headers');
    }
    // What a server without the doctor answers the same requests.
    expect(await get('/elsewhere', {'x-forwarded-for': '203.0.113.9'}), 503);
    gate.complete();
    expect(await blocked, 200);
  });

  test('with the doctor off the path is shed as any other', () async {
    await serve(doctor: false);
    final blocked = await fill();
    expect(await get(path, bearer), 503);
    gate.complete();
    expect(await blocked, 200);
  });

  test('the concurrency gate holds back the same requests it holds back '
      'elsewhere', () async {
    await serve(doctor: true, gated: true);
    final blocked = await fill();
    expect(
      await get(path, bearer).timeout(const Duration(seconds: 5)),
      200,
      reason: 'straight from this machine: not held back',
    );
    var answered = false;
    final forwarded = get(path, {
      ...bearer,
      'x-forwarded-for': '203.0.113.9',
    }).whenComplete(() => answered = true);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(answered, isFalse, reason: 'through a proxy: it waits its turn');
    gate.complete();
    expect(await blocked, 200);
    expect(await forwarded, 404);
  });
}
