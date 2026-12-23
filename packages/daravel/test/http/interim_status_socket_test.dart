import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A status below 200 is a word before the answer, not the answer: the
/// client waits on, and would take the answer to its next request on the
/// connection for the one to this.
void main() {
  late ServerEngine engine;
  late MemoryHandler log;
  var letGo = 0;

  setUp(() async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/ping', (request) => 'pong')
              ..get('/stream', (request) {
                final body = StreamController<List<int>>(
                  onCancel: () => letGo++,
                );
                addTearDown(body.close);
                return Response(status: 103, body: StreamBody(body.stream));
              })
              ..get('/long', (request) {
                final body = StreamController<List<int>>(
                  onCancel: () => letGo++,
                );
                addTearDown(body.close);
                return Response(body: StreamBody(body.stream));
              })
              ..get(
                '/{status}',
                (request) => Response.text(
                  'early',
                  status: int.parse(request.uri.pathSegments.single),
                ),
              );
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    log = MemoryHandler();
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: [log]),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// The answers to [path] and then `/ping`, sent in one write.
  Future<List<String>> answers(String path, {String method = 'GET'}) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.write(
      '$method $path HTTP/1.1\r\nHost: a\r\n\r\n'
      'GET /ping HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n',
    );
    final all = await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 5));
    return [
      for (final answer in all.split('HTTP/1.1 ').skip(1))
        '${answer.substring(0, 3)} '
            '${answer.substring(answer.indexOf('\r\n\r\n') + 4)}',
    ];
  }

  for (final status in [100, 101, 103, 199, 0]) {
    test('a handler that answers $status is a mistake: 500, and the next '
        'request has its own answer', () async {
      final [first, second] = await answers('/$status');
      expect(first, startsWith('500 '));
      expect(first, contains('Server Error'));
      expect(first, isNot(contains('early')));
      expect(second, '200 pong');
      final said = log.records.where((r) => r.level == LogLevel.error).single;
      expect(said.message, contains('/$status'));
      expect(said.message, contains('answered with the status $status,'));
      expect(said.context, contains('request_id'));
    });
  }

  for (final method in ['GET', 'HEAD']) {
    test('the body of such an answer to a $method is let go', () async {
      letGo = 0;
      final [first, second] = await answers('/stream', method: method);
      expect(first, startsWith('500 '));
      expect(second, '200 pong');
      expect(letGo, 1);
    });
  }

  test('a stream that a HEAD does not send is let go', () async {
    letGo = 0;
    expect(await answers('/long', method: 'HEAD'), ['200 ', '200 pong']);
    expect(letGo, 1);
  });

  test('from 200 on nothing changes', () async {
    expect(await answers('/200'), ['200 early', '200 pong']);
    expect(await answers('/204'), ['204 ', '200 pong']);
    expect(log.records.where((r) => r.level == LogLevel.error), isEmpty);
  });
}
