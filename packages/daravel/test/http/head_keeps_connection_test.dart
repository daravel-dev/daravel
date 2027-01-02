/// The answer to a `HEAD` without a length ends with its headers: the
/// connection goes on, and the next request on it gets its own answer.
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('the connection goes on after the HEAD of a stream', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) => router.get(
            '/stream',
            (_) => Response.stream(
              Stream.value(utf8.encode('hello')),
              contentType: 'text/plain',
            ),
          ),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);

    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    String request(String method, {bool last = false}) =>
        '$method /stream HTTP/1.1\r\nhost: localhost\r\n'
        '${last ? 'connection: close\r\n' : ''}\r\n';
    socket.write(
      request('HEAD') + request('HEAD') + request('GET', last: true),
    );
    final received = await latin1.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 10));

    final answers = received.split('HTTP/1.1 200 OK\r\n').skip(1).toList();
    expect(answers, hasLength(3), reason: received);
    for (final head in answers.take(2)) {
      expect(head.toLowerCase(), isNot(contains('content-length')));
      expect(head, endsWith('\r\n\r\n'));
    }
    expect(answers.last, contains('hello'));
  });
}
