import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// Which host and which body length a request has when its head could be
/// read in two ways, over a real socket and on either HTTP engine (#762).
/// How a refusal looks is each engine's: `dart:io` closes some without an
/// answer. What holds on both is that no route runs, nothing after the
/// request is served and the connection closes.
void main() {
  late int reached;

  Future<ServerEngine> serve() async {
    reached = 0;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            Future<Map<String, Object?>> show(Request request) async {
              reached++;
              return {'host': request.host, 'body': await request.body()};
            }

            router.get('/show', show);
            router.post('/show', show);
            router.get('/a/show', show);
            router.post('/a/show', show);
          },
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
    return engine;
  }

  /// What comes back for [head], followed by a request that would be
  /// served, until the server closes.
  Future<String> send(ServerEngine engine, String head) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final received = BytesBuilder();
    final closed = Completer<void>();
    void close([Object? _]) {
      if (!closed.isCompleted) closed.complete();
    }

    socket.listen(received.add, onError: close, onDone: close);
    socket.write(
      '${head}GET /show HTTP/1.1\r\nHost: next.example\r\n'
      'Connection: close\r\n\r\n',
    );
    await closed.future.timeout(const Duration(seconds: 10));
    return latin1.decode(received.takeBytes());
  }

  List<String> statuses(String text) => [
    for (final match in RegExp(r'HTTP/1\.[01] (\d{3})').allMatches(text))
      match.group(1)!,
  ];

  group('more than one Host line is refused with 400', () {
    for (final (label, head) in [
      ('two alike', 'GET /show HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n'),
      ('two that differ', 'GET /show HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n'),
      (
        'in other capitals, apart, one empty',
        'GET /show HTTP/1.1\r\nHOST:\r\nAccept: */*\r\nhost: b\r\n\r\n',
      ),
      ('HTTP/1.0', 'GET /show HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n'),
      (
        'beside an absolute target',
        'GET http://a/show HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n',
      ),
      (
        'with a body',
        'POST /show HTTP/1.1\r\nHost: a\r\nHost: b\r\n'
            'Content-Length: 3\r\n\r\nabc',
      ),
    ]) {
      test(label, () async {
        final text = await send(await serve(), head);
        expect(statuses(text), ['400'], reason: text);
        expect(reached, 0);
      });
    }
  });

  group('a backslash in the path of a target is refused with 400', () {
    for (final (label, head) in [
      ('alone', 'GET /a\\show HTTP/1.1\r\nHost: a\r\n\r\n'),
      (
        'in an absolute target',
        'GET http://a/a\\show HTTP/1.1\r\nHost: a\r\n\r\n',
      ),
      ('HTTP/1.0', 'GET /a\\show HTTP/1.0\r\nHost: a\r\n\r\n'),
      (
        'with a body',
        'POST /a\\show HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\n\r\nabc',
      ),
    ]) {
      test(label, () async {
        final text = await send(await serve(), head);
        expect(statuses(text), ['400'], reason: text);
        expect(reached, 0);
      });
    }

    test('one that ends the host', () async {
      final text = await send(
        await serve(),
        'GET http://a\\show HTTP/1.1\r\nHost: a\r\n\r\n',
      );
      // relic_native goes on with the next request after its own 400.
      expect(statuses(text).first, '400', reason: text);
      expect(reached, statuses(text).length - 1);
    });

    test('one in the query, or written %5C, is served', () async {
      final engine = await serve();
      for (final target in [
        '/show?file=C:\\a\\b',
        '/show?a=1?\\',
        '/a%5Cshow',
      ]) {
        final text = await send(
          engine,
          'GET $target HTTP/1.1\r\nHost: a\r\n\r\n',
        );
        expect(statuses(text), [
          target.startsWith('/a') ? '404' : '200',
          '200',
        ], reason: text);
      }
    });
  });

  group('two readings of the body are refused, the next request too', () {
    const post = 'POST /show HTTP/1.1\r\nHost: a.example\r\n';
    for (final (label, head) in [
      (
        'two equal Content-Length lines',
        '${post}Content-Length: 3\r\nContent-Length: 3\r\n\r\nabc',
      ),
      (
        'two different Content-Length lines',
        '${post}Content-Length: 3\r\nContent-Length: 4\r\n\r\nabc',
      ),
      ('a Content-Length list', '${post}Content-Length: 3, 3\r\n\r\nabc'),
      (
        'Content-Length before Transfer-Encoding',
        '${post}Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n'
            '0\r\n\r\n',
      ),
      (
        'Content-Length after Transfer-Encoding',
        '${post}Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n'
            '0\r\n\r\n',
      ),
      (
        'Transfer-Encoding on HTTP/1.0',
        'POST /show HTTP/1.0\r\nHost: a.example\r\n'
            'Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n',
      ),
    ]) {
      test(label, () async {
        final text = await send(await serve(), head);
        expect(statuses(text), anyOf(isEmpty, ['400']), reason: text);
        expect(reached, 0);
      });
    }
  });

  test('an absolute target names the host, whatever Host says', () async {
    final text = await send(
      await serve(),
      'GET http://target.example/show HTTP/1.1\r\nHost: a.example\r\n\r\n',
    );
    if (onNativeCore) {
      // Of the same host only.
      expect(statuses(text), ['400'], reason: text);
      expect(reached, 0);
      final same = await send(
        await serve(),
        'GET http://a.example/show HTTP/1.1\r\nHost: a.example\r\n\r\n',
      );
      expect(statuses(same), ['200', '200'], reason: same);
      expect(same, contains('"host":"a.example"'));
      return;
    }
    expect(statuses(text), ['200', '200'], reason: text);
    expect(text, contains('"host":"target.example"'));
    expect(text, contains('"host":"next.example"'));
    expect(text, isNot(contains('"host":"a.example"')));
  });

  test('HTTP/1.0 without Host is served', () async {
    final text = await send(await serve(), 'GET /show HTTP/1.0\r\n\r\n');
    expect(statuses(text), ['200'], reason: text);
    expect(text, contains('"host":"127.0.0.1"'));
  });
}
