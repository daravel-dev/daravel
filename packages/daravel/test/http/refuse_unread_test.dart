import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/graceful_server_socket.dart';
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

  for (final (name, request) in [
    (
      'a space before the colon of a header',
      'POST /echo HTTP/1.1\r\nTransfer-Encoding : chunked\r\n\r\n',
    ),
    (
      'a space before the first header',
      'POST /echo HTTP/1.1\r\n Transfer-Encoding: chunked\r\n\r\n',
    ),
    ('a NUL in a header value', 'GET /echo HTTP/1.1\r\nX: a\x00b\r\n\r\n'),
    (
      'two lengths',
      'POST /echo HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n',
    ),
    ('a target that is no URL', 'GET http://a:b/echo HTTP/1.1\r\n\r\n'),
  ]) {
    test('$name ends the connection, as without a refusal', () async {
      client.write('${request}GET /echo HTTP/1.1\r\nHost: a\r\n\r\n');
      await isClosed();
      expect(engine.shedRequests, 0);
      client = await Socket.connect('127.0.0.1', engine.port!);
      addTearDown(client.destroy);
      replies = StreamIterator(client);
      client.write(request);
      await isClosed();
      expect(engine.shedRequests, 0);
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
          refusal: (_, _) {
            refused++;
            return answer;
          },
        );
        socket.listen((_) {
          handed++;
          socket.add(answer);
          // Closed with its connection.
          // ignore: close_sinks
          final connection = RequestFramingSocket.handing!;
          connection.answered(connection.number);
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
        refusal: (_, _) => answer,
        refuses: (_) => isRefusing,
        idleTimeout: const Duration(minutes: 1),
      );
      socket.listen((_) {
        handed++;
        socket.add(answer);
        // Closed with its connection.
        // ignore: close_sinks
        final connection = RequestFramingSocket.handing!;
        connection.answered(connection.number);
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

  test('a request that ends its connection is refused without dart:io where '
      'the refusal ends it as well: while the server stops', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    var isStopping = false;
    var handed = 0;
    server.listen((connection) {
      // Closed with its connection.
      // ignore: close_sinks
      final socket = RequestFramingSocket(
        connection,
        refusal: (_, _) => utf8.encode('no'),
        closes: () => isStopping,
      );
      socket.listen((_) {
        handed++;
        socket.add(utf8.encode('read'));
        socket.close().ignore();
      });
    });
    Future<String> ask(String head) async {
      final one = await Socket.connect('127.0.0.1', server.port);
      addTearDown(one.destroy);
      one.write('$head\r\n\r\n');
      return latin1.decode(await one.expand((bytes) => bytes).toList());
    }

    for (final head in [
      'GET / HTTP/1.1\r\nHost: a\r\nConnection: close',
      'GET / HTTP/1.0\r\nHost: a', // As nginx asks, unless told otherwise.
    ]) {
      isStopping = false;
      expect(await ask(head), 'read');
      isStopping = true;
      expect(await ask(head), 'no');
    }
    expect(handed, 2);
  });

  test('two requests at once cost the connection the cheap refusal only until '
      'the next that dart:io serves', () async {
    var isRefusing = false;
    var refused = 0;
    final answer = ascii.encode(
      'HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\n\r\n',
    );
    final socket = await GracefulServerSocket.bind(
      '127.0.0.1',
      0,
      wrap: (connection) => RequestFramingSocket(
        connection,
        refusal: (_, _) {
          refused++;
          return answer;
        },
        refuses: (_) => isRefusing,
        idleTimeout: const Duration(minutes: 1),
      ),
    );
    addTearDown(socket.finish);
    final served = <String>[];
    final server = HttpServer.listenOn(socket);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      // As the engine does.
      // Closed with its connection.
      // ignore: close_sinks
      final connection = RequestFramingSocket.handing;
      final number = connection?.number ?? 0;
      served.add(request.uri.path);
      request.response.headers.contentLength = 0;
      await request.response.close();
      connection?.answered(number);
    });
    final one = await Socket.connect('127.0.0.1', socket.port);
    addTearDown(one.destroy);
    one.setOption(SocketOption.tcpNoDelay, true);
    final taken = StreamIterator(one);
    var read = '';
    Future<int> next() async {
      while (!read.contains('\r\n\r\n')) {
        expect(await taken.moveNext(), isTrue);
        read += latin1.decode(taken.current);
      }
      final status = int.parse(read.substring(9, 12));
      read = read.substring(read.indexOf('\r\n\r\n') + 4);
      return status;
    }

    String ask(String path) => 'GET $path HTTP/1.1\r\nHost: a\r\n\r\n';
    one.write(ask('/a') + ask('/b'));
    expect([await next(), await next()], [200, 200]);
    // Nobody can tell that the answer to the second is out.
    isRefusing = true;
    one.write(ask('/c'));
    expect(await next(), 200);
    expect(refused, 0);
    await pumpEventQueue();
    one.write(ask('/d'));
    expect(await next(), 503);
    // And never before an answer that is under way.
    isRefusing = false;
    one.write(ask('/e') + ask('/f') + ask('/g'));
    await one.flush();
    isRefusing = true;
    one.write(ask('/h'));
    expect([await next(), await next(), await next()], [200, 200, 200]);
    await next();
    expect(served.take(6), ['/a', '/b', '/c', '/e', '/f', '/g']);
  });
}
