import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/engine.dart';

/// A client may send its next request before it has read the last answer
/// (RFC 9112 §9.3.2), and gets the answers in the order of its requests:
/// also when one of them is refused, whatever the server is still doing for
/// the ones before it, and wherever the network cuts the bytes.
void main() {
  late ServerEngine engine;

  /// What `/held` waits for.
  late Completer<void> hold;

  setUp(() async {
    Future<void> aWhile() =>
        Future<void>.delayed(const Duration(milliseconds: 8));
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.any('/slow', (_) async {
              await aWhile();
              return 'slow';
            });
            router.get('/parts', (_) {
              Stream<List<int>> parts() async* {
                for (final part in const ['one', 'two', 'three']) {
                  yield utf8.encode(part);
                  await aWhile();
                }
              }

              return Response.stream(parts(), contentType: 'text/plain');
            });
            router.get('/large', (_) async {
              await aWhile();
              return 'large' * 200000;
            });
            router.post('/body', (request) async {
              final body = utf8.decode(await request.bytes());
              await aWhile();
              return 'got $body';
            });
            router.get('/quick', (_) => 'quick');
            router.get('/held', (_) async {
              await hold.future;
              return 'held';
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        // The request under way is all it takes: any other is refused.
        maxInFlight: 1,
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// Sends [parts], a pause after each, and reads the answers to
  /// [methods].
  Future<List<({int status, String body})>> exchange(
    List<List<int>> parts,
    List<String> methods,
  ) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
      final reader = _Answers(socket);
      for (final part in parts) {
        socket.add(part);
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      return [for (final method in methods) await reader.next(method)];
    } finally {
      socket.destroy();
    }
  }

  const get = 'GET /quick HTTP/1.1\r\nHost: a\r\n\r\n';
  const head = 'HEAD /slow HTTP/1.1\r\nHost: a\r\n\r\n';
  const slow = 'GET /slow HTTP/1.1\r\nHost: a\r\n\r\n';
  const held = 'GET /held HTTP/1.1\r\nHost: a\r\n\r\n';
  const parts = 'GET /parts HTTP/1.1\r\nHost: a\r\n\r\n';
  const large = 'GET /large HTTP/1.1\r\nHost: a\r\n\r\n';
  const post = 'POST /body HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\n';
  const chunked =
      'POST /body HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n'
      '5\r\nhello\r\n0\r\n\r\n';

  for (final (name, first, method, answer) in [
    ('one under way', slow, 'GET', 'slow'),
    ('one that streams', parts, 'GET', 'onetwothree'),
    ('a large one', large, 'GET', 'large' * 200000),
    ('one to a HEAD', head, 'HEAD', ''),
    ('one to a body', '${post}hello', 'POST', 'got hello'),
  ]) {
    test('$name comes before that of the request behind it, which is '
        'refused or served', () async {
      for (var round = 0; round < 5; round++) {
        final answers = await exchange(
          [utf8.encode(first), utf8.encode(get), utf8.encode(get)],
          [method, 'GET', 'GET'],
        );
        expect(answers.first, (status: 200, body: answer));
        for (final next in answers.skip(1)) {
          expect(
            next,
            anyOf(
              (status: 200, body: 'quick'),
              (status: 503, body: '{"message":"Service Unavailable"}'),
            ),
          );
        }
      }
    });
  }

  test('a body that comes after a while: nothing behind it is answered '
      'first', () async {
    final answers = await exchange(
      [utf8.encode(post), utf8.encode('hel'), utf8.encode('lo$get')],
      ['POST', 'GET'],
    );
    expect(answers.first, (status: 200, body: 'got hello'));
  });

  test('wherever the bytes are cut', () async {
    final all = utf8.encode('$slow$get$head${post}hello$chunked$get');
    const methods = ['GET', 'GET', 'HEAD', 'POST', 'POST', 'GET'];
    Future<void> cutAt(int at) async {
      final answers = await exchange([
        Uint8List.sublistView(all, 0, at),
        Uint8List.sublistView(all, at),
      ], methods);
      final said = [
        for (final (:status, :body) in answers)
          if (status == 503) 'refused' else body,
      ];
      const bodies = ['slow', 'quick', '', 'got hello', 'got hello', 'quick'];
      for (final (i, body) in bodies.indexed) {
        expect(said[i], anyOf(body, 'refused'), reason: 'cut at $at: $said');
      }
    }

    for (var at = 1; at < all.length; at++) {
      await cutAt(at);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a connection that was answered is refused again', () async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final other = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(other.destroy);
    final answers = _Answers(socket);
    final others = _Answers(other);
    for (var round = 0; round < 10; round++) {
      socket.write(get);
      expect((await answers.next('GET')).body, 'quick');
      while (engine.inFlight > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      hold = Completer<void>();
      other.write(held);
      while (engine.inFlight == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      socket.write(get);
      expect((await answers.next('GET')).status, 503);
      hold.complete();
      expect((await others.next('GET')).body, 'held');
      while (engine.inFlight > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }
  });

  test('a head with too many headers is refused as one, and its connection '
      'closed: nothing behind it is read', () async {
    if (dartIoOnly('the native engine reads what is behind such a head')
        case final why?) {
      markTestSkipped(why);
      return;
    }
    final other = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(other.destroy);
    hold = Completer<void>();
    other.write(held);
    while (engine.inFlight == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    final answers = _Answers(socket);
    socket.write(
      'GET /quick HTTP/1.1\r\nHost: a\r\n'
      '${[for (var i = 0; i < 100; i++) 'X-$i: 1\r\n'].join()}\r\n$get',
    );
    expect((await answers.next('GET')).status, 431);
    await expectLater(
      answers._bytes.moveNext().timeout(const Duration(seconds: 10)),
      completion(isFalse),
    );
    hold.complete();
  });
}

/// The answers on one connection, one after the other.
final class _Answers {
  _Answers(Stream<List<int>> socket) : _bytes = StreamIterator(socket);

  final StreamIterator<List<int>> _bytes;
  String _unread = '';

  Future<void> _more() async {
    if (!await _bytes.moveNext().timeout(const Duration(seconds: 10))) {
      fail('the connection was closed after: "$_unread"');
    }
    _unread += latin1.decode(_bytes.current);
  }

  Future<String> _until(String end) async {
    while (!_unread.contains(end)) {
      await _more();
    }
    final at = _unread.indexOf(end);
    final taken = _unread.substring(0, at);
    _unread = _unread.substring(at + end.length);
    return taken;
  }

  Future<String> _take(int length) async {
    while (_unread.length < length) {
      await _more();
    }
    final taken = _unread.substring(0, length);
    _unread = _unread.substring(length);
    return taken;
  }

  Future<({int status, String body})> next(String method) async {
    final lines = (await _until('\r\n\r\n')).toLowerCase().split('\r\n');
    final match = RegExp(r'^http/1\.1 (\d{3}) ').firstMatch(lines.first);
    if (match == null) {
      fail('not the start of an answer: "${lines.first}"');
    }
    final status = int.parse(match.group(1)!);
    if (method == 'HEAD') {
      return (status: status, body: '');
    }
    if (lines.contains('transfer-encoding: chunked')) {
      var body = '';
      while (true) {
        final size = int.parse(await _until('\r\n'), radix: 16);
        body += await _take(size);
        await _until('\r\n');
        if (size == 0) {
          return (status: status, body: body);
        }
      }
    }
    final length = lines.firstWhere((l) => l.startsWith('content-length: '));
    return (status: status, body: await _take(int.parse(length.substring(16))));
  }
}
