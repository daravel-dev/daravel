import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// A worker that refuses answers a request which arrived whole itself,
/// before `dart:io` reads it. Whoever is refused must not be able to tell.
void main() {
  late ServerEngine engine;
  late Completer<void> gate;
  late Socket client;
  late StreamIterator<List<int>> replies;
  var unread = '';

  setUp(() async {
    gate = Completer<void>();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.any('/echo', (request) async => 'served');
            router.get('/block', (request) async {
              await gate.future;
              return 'released';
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
        maxInFlight: 1,
        idleTimeout: Duration(seconds: 1),
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    addTearDown(engine.stop);
    final held = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(held.destroy);
    held.write('GET /block HTTP/1.1\r\nHost: a\r\n\r\n');
    while (engine.inFlight == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    addTearDown(() => gate.isCompleted ? null : gate.complete());
    client = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(client.destroy);
    client.setOption(SocketOption.tcpNoDelay, true);
    replies = StreamIterator(client);
    unread = '';
  });

  /// The next response: its status, headers and body.
  Future<({int status, Map<String, String> headers, String body})> next({
    bool head = false,
  }) async {
    Future<void> more() async {
      if (!await replies.moveNext().timeout(const Duration(seconds: 10))) {
        fail('the connection was closed after: "$unread"');
      }
      unread += latin1.decode(replies.current);
    }

    while (!unread.contains('\r\n\r\n')) {
      await more();
    }
    final end = unread.indexOf('\r\n\r\n');
    final lines = unread.substring(0, end).split('\r\n');
    unread = unread.substring(end + 4);
    final headers = {
      for (final line in lines.skip(1))
        line.substring(0, line.indexOf(':')).toLowerCase(): line
            .substring(line.indexOf(':') + 1)
            .trim(),
    };
    final length = head ? 0 : int.parse(headers['content-length']!);
    while (unread.length < length) {
      await more();
    }
    final body = unread.substring(0, length);
    unread = unread.substring(length);
    return (
      status: int.parse(lines.first.split(' ')[1]),
      headers: headers,
      body: body,
    );
  }

  Future<void> isClosed() async {
    expect(unread, isEmpty);
    expect(
      await replies.moveNext().timeout(const Duration(seconds: 10)),
      isFalse,
    );
  }

  test('says what the refusal of a request dart:io read says', () async {
    client.write('GET /echo HTTP/1.1\r\nHost: a\r\n\r\n');
    final unreadOne = await next();
    // An escape in the path: left to dart:io.
    client.write('GET /ech%6f HTTP/1.1\r\nHost: a\r\n\r\n');
    final readOne = await next();
    expect(unreadOne.status, 503);
    expect(unreadOne.headers['retry-after'], matches(r'^[123]$'));
    expect(jsonDecode(unreadOne.body), {'message': 'Service Unavailable'});
    expect(readOne.status, unreadOne.status);
    expect(readOne.body, unreadOne.body);
    expect(
      {...readOne.headers, 'retry-after': ''},
      {...unreadOne.headers, 'retry-after': ''},
    );
    expect(engine.shedRequests, 2);
  });

  test('keeps the connection, also after a body, and serves on it '
      'afterwards', () async {
    client.write(
      'POST /echo?a=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello',
    );
    expect((await next()).status, 503);
    client.write(
      'POST /echo HTTP/1.1\r\nHost: a\r\nConnection: Keep-Alive\r\n'
      'Transfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n',
    );
    expect((await next()).status, 503);
    gate.complete();
    while (engine.inFlight > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    client.write(
      'POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\nhi',
    );
    final served = await next();
    expect(served.status, 200);
    expect(served.body, 'served');
    expect(engine.shedRequests, 2);
  });

  test('a request in two parts, and two in one, get an answer each', () async {
    client.write('GET /echo HTTP/1.1\r\nHo');
    await client.flush();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    client.write('st: a\r\n\r\n');
    expect((await next()).status, 503);
    client.write('GET /echo HTTP/1.1\r\nHost: a\r\n\r\n' * 2);
    expect((await next()).status, 503);
    expect((await next()).status, 503);
    expect(engine.shedRequests, 3);
  });

  test('a health check is answered', () async {
    client.write('GET /up?x HTTP/1.1\r\nHost: a\r\n\r\n');
    expect((await next()).status, 200);
    expect(engine.shedRequests, 0);
  });

  test('a HEAD gets no body', () async {
    client.write('HEAD /echo HTTP/1.1\r\nHost: a\r\n\r\n');
    expect((await next(head: true)).status, 503);
    client.write('GET /echo HTTP/1.1\r\nHost: a\r\n\r\n');
    expect((await next()).status, 503);
  });

  for (final (name, request) in [
    ('HTTP/1.0', 'GET /echo HTTP/1.0\r\nHost: a\r\n\r\n'),
    ('Connection: close', 'GET /echo HTTP/1.1\r\nConnection: close\r\n\r\n'),
  ]) {
    test('$name closes the connection after the answer', () async {
      client.write(request);
      expect((await next()).status, 503);
      await isClosed();
    });
  }

  test('a connection that is only refused is not taken for idle', () async {
    final clock = Stopwatch()..start();
    var refused = 0;
    while (clock.elapsedMilliseconds < 2600) {
      client.write('GET /echo HTTP/1.1\r\nHost: a\r\n\r\n');
      expect((await next()).status, 503);
      refused++;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    expect(engine.shedRequests, refused);
  });

  test(
    'every so often one is left to dart:io, which reads no more until '
    'its answer is taken: a client that only sends fills no memory',
    () async {
      final server = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(server.close);
      final answer = utf8.encode('no');
      var refused = 0;
      var handed = 0;
      server.listen((connection) {
        // Closed with its connection.
        // ignore: close_sinks
        final socket = RequestFramingSocket(
          connection,
          refusal: (_) {
            refused++;
            return answer;
          },
        );
        socket.listen((_) {
          handed++;
          socket.add(answer);
          RequestFramingSocket.handing!.answered();
        });
      });
      final one = await Socket.connect('127.0.0.1', server.port);
      addTearDown(one.destroy);
      final taken = StreamIterator(one);
      for (var i = 0; i < 100; i++) {
        one.write('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
        expect(await taken.moveNext(), isTrue);
      }
      expect(handed, 3);
      expect(refused, 97);
    },
  );

  test('a request right after one that was served is refused as well, without '
      'dart:io', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final answer = utf8.encode('no');
    var isRefusing = false;
    var handed = 0;
    server.listen((connection) {
      // Closed with its connection.
      // ignore: close_sinks
      final socket = RequestFramingSocket(
        connection,
        refusal: (_) => answer,
        refuses: () => isRefusing,
        idleTimeout: const Duration(minutes: 1),
      );
      socket.listen((_) {
        handed++;
        socket.add(answer);
        RequestFramingSocket.handing!.answered();
      });
    });
    final one = await Socket.connect('127.0.0.1', server.port);
    addTearDown(one.destroy);
    final taken = StreamIterator(one);
    for (var i = 0; i < 20; i++) {
      isRefusing = i.isOdd;
      one.write('GET / HTTP/1.1\r\nHost: a\r\n\r\n');
      expect(await taken.moveNext(), isTrue);
    }
    expect(handed, 10);
  });
}
