import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// A socket that keeps the size of every write.
final class _Written extends Stream<Uint8List> implements Socket {
  _Written(this._inner, this.sizes);

  final Socket _inner;
  final List<int> sizes;

  @override
  void add(List<int> data) {
    sizes.add(data.length);
    _inner.add(data);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(
    stream.map((chunk) {
      sizes.add(chunk.length);
      return chunk;
    }),
  );

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  Future<void> get done => _inner.done;

  @override
  InternetAddress get address => _inner.address;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get port => _inner.port;

  @override
  int get remotePort => _inner.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late GracefulServerSocket listener;
  late HttpServer server;
  late Response Function(HttpRequest request) answer;
  late List<int> sizes;

  setUp(() async {
    sizes = [];
    listener = await GracefulServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      wrap: (connection) => RequestFramingSocket(_Written(connection, sizes)),
    );
    server = HttpServer.listenOn(listener);
    server.listen((request) async {
      await answer(request)
          .writeTo(request.response, head: request.method == 'HEAD');
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await listener.close();
  });

  /// What the server sends for [requests] on one connection, until it is
  /// closed: the last request asks for that.
  Future<String> exchange(List<String> requests) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      listener.port,
    );
    try {
      socket.add(latin1.encode(requests.join()));
      final all = BytesBuilder();
      await socket.forEach(all.add).timeout(const Duration(seconds: 10));
      return latin1.decode(all.takeBytes());
    } finally {
      socket.destroy();
    }
  }

  String request(String line, {bool last = false, String rest = '\r\n'}) =>
      '$line HTTP/1.1\r\nHost: a.test\r\n'
      '${last ? 'Connection: close\r\n' : ''}$rest';

  test(
    'head and body are one write, for each response of a connection',
    () async {
      answer = (request) => Response.text('hello ${request.uri.path}');
      final sent = await exchange([
        request('GET /one'),
        request('GET /two', last: true),
      ]);
      expect(sizes, hasLength(2));
      expect(sizes[0] + sizes[1], sent.length);
      expect('HTTP/1.1 200 OK'.allMatches(sent), hasLength(2));
      expect(sent, contains('content-length: 10\r\n'));
      expect(sent, contains('\r\n\r\nhello /oneHTTP/1.1'));
      expect(sent, endsWith('\r\n\r\nhello /two'));
    },
  );

  test('bodies around the largest held one arrive whole', () async {
    const limit = RequestFramingSocket.largestWhole;
    for (final size in [1, 8191, 8192, 8193, limit, limit + 1, 300000]) {
      sizes.clear();
      final body = Uint8List.fromList([
        for (var i = 0; i < size; i++) 97 + i % 26,
      ]);
      answer = (_) => Response.bytes(body, contentType: 'text/plain');
      final sent = await exchange([request('GET /', last: true)]);
      expect(sent, contains('content-length: $size\r\n'));
      expect(sent.split('\r\n\r\n').last, latin1.decode(body));
      expect(sizes, hasLength(size <= limit ? 1 : greaterThan(1)));
    }
  });

  test('an answer without a body, and a HEAD', () async {
    answer = (request) => request.uri.path == '/empty'
        ? Response.noContent()
        : Response.text('hello');
    final sent = await exchange([
      request('HEAD /'),
      request('GET /empty'),
      request('GET /', last: true),
    ]);
    final parts = sent.split('\r\n\r\n');
    expect(parts, hasLength(4));
    expect(parts[0], contains('content-length: 5'));
    expect(parts[1], startsWith('HTTP/1.1 204 No Content'));
    expect(parts[3], 'hello');
  });

  test(
    'a body the application did not read comes first off the socket',
    () async {
      answer = (_) => Response.text('hello');
      final sent = await exchange([
        request('POST /', rest: 'Content-Length: 5\r\n\r\nabcde'),
        request('GET /', last: true),
      ]);
      expect('\r\n\r\nhello'.allMatches(sent), hasLength(2));
      expect(sizes, hasLength(2));
    },
  );

  test('a stream is written as it comes', () async {
    final first = Completer<void>();
    final more = Completer<void>();
    answer = (_) => Response.stream(() async* {
      yield utf8.encode('one');
      first.complete();
      await more.future;
      yield utf8.encode('two');
    }(), contentType: 'text/plain');
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      listener.port,
    );
    addTearDown(socket.destroy);
    socket.add(latin1.encode(request('GET /', last: true)));
    final seen = StringBuffer();
    final one = Completer<void>();
    final done = socket.forEach((chunk) {
      seen.write(latin1.decode(chunk));
      if ('$seen'.contains('one') && !one.isCompleted) {
        one.complete();
      }
    });
    await first.future;
    await one.future.timeout(const Duration(seconds: 10));
    expect('$seen', isNot(contains('two')));
    more.complete();
    await done.timeout(const Duration(seconds: 10));
    expect('$seen', endsWith('3\r\ntwo\r\n0\r\n\r\n'));
  });
}
