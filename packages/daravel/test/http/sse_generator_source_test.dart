import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// An `async*` source of `Response.sse` that waits for something: it lets go
/// of its stream at its next `yield` only, which may never come. The response
/// does not wait for that.
void main() {
  late Application app;
  late ServerEngine engine;
  late Completer<void> next;
  late Completer<void> left;

  setUp(() async {
    next = Completer<void>();
    left = Completer<void>();
    Stream<Object?> waiting() async* {
      try {
        yield 'first';
        await next.future;
        yield 'second';
      } finally {
        left.complete();
      }
    }

    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) => r.get(
            '/events',
            (_) => Response.sse(
              waiting(),
              heartbeat: const Duration(milliseconds: 50),
            ),
          ),
        )
        .create();
    await app.boot();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
  });

  tearDown(() async {
    if (!next.isCompleted) {
      next.complete();
    }
    await engine.stop(force: true);
    await app.shutdown();
  });

  /// What a client has got, and when the response ended for it.
  Future<(HttpClient, StringBuffer, Future<void>)> listen() async {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.get('127.0.0.1', engine.port!, '/api/events');
    final response = await request.close();
    final got = StringBuffer();
    final first = Completer<void>();
    final ended = Completer<void>();
    response
        .transform(utf8.decoder)
        .listen(
          (text) {
            got.write(text);
            if ('$got'.contains('first') && !first.isCompleted) {
              first.complete();
            }
          },
          onError: (Object _) {},
          onDone: ended.complete,
        );
    await first.future.timeout(const Duration(seconds: 5));
    return (client, got, ended.future);
  }

  test('the stream ends as the server drains', () async {
    final (_, got, ended) = await listen();
    app.drainSignal.signal();
    await ended.timeout(const Duration(seconds: 3));
    expect('$got', matches(RegExp(r'retry: \d+\n\n')));
    expect('$got', contains('data: </stream>'));
    expect(left.isCompleted, isFalse, reason: 'it waits still');
    next.complete();
    await left.future.timeout(const Duration(seconds: 3));
    expect('$got', isNot(contains('second')));
  });

  test('the request ends when the client goes away', () async {
    final (client, _, _) = await listen();
    expect(engine.inFlight, 1);
    client.close(force: true);
    final watch = Stopwatch()..start();
    while (engine.inFlight > 0 && watch.elapsed.inSeconds < 5) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(engine.inFlight, 0);
  });
}
