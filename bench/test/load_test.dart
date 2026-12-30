import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_bench/load.dart';
import 'package:test/test.dart';

/// The load generator against servers whose answers are written by hand:
/// what it sends, what it takes for a whole answer, and what it counts.
void main() {
  const short = Duration(milliseconds: 300);

  Future<LoadResult> load(
    _Peer peer, {
    LoadSpec spec = const LoadSpec('GET', '/ping'),
    int connections = 2,
    int clientIsolates = 1,
  }) => runLoad(
    peer.port,
    spec,
    connections: connections,
    clientIsolates: clientIsolates,
    duration: short,
    warmup: const Duration(milliseconds: 20),
    patience: const Duration(milliseconds: 200),
  );

  Future<_Peer> peer(_Answer Function(int number) answer) async {
    final peer = await _Peer.start(answer);
    addTearDown(peer.close);
    return peer;
  }

  test(
    'an answer is whole after its Content-Length, however it is cut',
    () async {
      const answer =
          'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n'
          'cONTENT-lENGTH: 11\r\n\r\nhello world';
      // Cut in the head's last line break and in the body.
      final cut = answer.indexOf('\r\n\r\n') + 3;
      final server = await peer(
        (_) => _Answer([
          answer.substring(0, cut),
          answer.substring(cut, cut + 4),
          answer.substring(cut + 4),
        ]),
      );
      final result = await load(server);
      expect(result.errors, 0);
      expect(result.requests, greaterThan(5));
      expect(server.early, 0, reason: 'a request before the answer was whole');
      expect(server.accepted, 4, reason: 'two connections, warm-up and load');
    },
  );

  test('a chunked answer ends with its last chunk and its trailer', () async {
    final server = await peer(
      (_) => const _Answer([
        'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n'
            '5;name=value\r\nhello\r\nA\r\n 0\r\n\r\nworl\r\n',
        '0\r\nX-Trailer: 1\r\n',
        '\r\n',
      ]),
    );
    final result = await load(server);
    expect(result.errors, 0);
    expect(result.requests, greaterThan(5));
    expect(server.early, 0);
    expect(server.accepted, 4);
  });

  test('204 and 304 have no body, and the connection goes on', () async {
    final server = await peer(
      (n) => _Answer([
        n.isEven
            ? 'HTTP/1.1 204 No Content\r\n\r\n'
            : 'HTTP/1.1 304 Not Modified\r\nContent-Length: 40\r\n\r\n',
      ]),
    );
    final result = await load(server);
    expect(result.errors, 0);
    expect(result.requests, greaterThan(20));
    expect(server.accepted, 4);
  });

  test('after Connection: close a new connection is opened', () async {
    final server = await peer(
      (_) => const _Answer([
        'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok',
      ], close: true),
    );
    final result = await load(server);
    expect(result.errors, 0);
    expect(result.requests, greaterThan(5));
    expect(server.accepted, greaterThanOrEqualTo(result.requests));
  });

  test('a body without a length ends with its connection', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\n\r\nsome text'], close: true),
    );
    final result = await load(server);
    expect(result.errors, 0);
    expect(result.requests, greaterThan(5));
  });

  test('a 503 is shed, another status from 400 on an error', () async {
    final server = await peer((n) {
      final status = switch (n % 3) {
        0 => '200 OK',
        1 => '503 Service Unavailable',
        _ => '404 Not Found',
      };
      return _Answer(['HTTP/1.1 $status\r\nContent-Length: 1\r\n\r\nx']);
    });
    final result = await load(server, connections: 1);
    expect(result.requests, greaterThan(5));
    expect(result.shed, closeTo(result.requests, 2));
    expect(result.errors, closeTo(result.requests, 2));
  });

  test(
    'a connection that ends in an answer is an error, and the load goes on',
    () async {
      final server = await peer(
        (n) => n.isEven
            ? const _Answer([
                'HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\ncut',
              ], close: true)
            : const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n']),
      );
      final result = await load(server, connections: 1);
      expect(result.errors, greaterThan(2));
      expect(result.requests, greaterThan(2));
    },
  );

  test('an answer that stops half way does not hold the run', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\ncut']),
    );
    final result = await load(server).timeout(const Duration(seconds: 20));
    expect(result.requests, 0);
    expect(result.errors, 2, reason: 'one on each connection');
  });

  test('a connection that is reset is no end of an answer', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\n\r\nsome'], reset: true),
    );
    final result = await load(server, connections: 1);
    expect(result.requests, 0);
    expect(result.errors, greaterThan(0));
  }, skip: Platform.isWindows ? 'dart:io tells a reset as an end there' : null);

  test('every connection asked for is opened', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n']),
    );
    await load(server, connections: 10, clientIsolates: 4);
    expect(server.accepted, 20, reason: 'ten in the warm-up, ten in the load');
  });

  test('what is no HTTP answer is an error', () async {
    final server = await peer((_) => const _Answer(['hello\r\n\r\n']));
    final result = await load(server, connections: 1);
    expect(result.requests, 0);
    expect(result.errors, greaterThan(0));
  });

  test('a server that is gone gives errors, not an endless run', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final result = await runLoad(
      port,
      const LoadSpec('GET', '/'),
      connections: 1,
      clientIsolates: 1,
      duration: short,
      warmup: const Duration(milliseconds: 20),
    ).timeout(const Duration(seconds: 20));
    expect(result.requests, 0);
    expect(result.errors, greaterThan(0));
  });

  test(
    'sends the method, the path, the headers and the JSON of its turn',
    () async {
      final server = await peer(
        (_) => const _Answer([
          'HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n',
        ]),
      );
      final result = await load(
        server,
        connections: 1,
        spec: LoadSpec(
          'POST',
          '/api/users?x=1',
          json: (i) => {'name': 'Bénch', 'i': i},
          headers: const {'Authorization': 'Bearer token'},
        ),
      );
      expect(result.errors, 0);
      final first = server.requests.first;
      expect(first.line, 'POST /api/users?x=1 HTTP/1.1');
      expect(first.headers['host'], '127.0.0.1:${server.port}');
      expect(first.headers['authorization'], 'Bearer token');
      expect(first.headers['content-type'], startsWith('application/json'));
      final bodies = [
        for (final request in server.requests)
          jsonDecode(request.body) as Map<String, Object?>,
      ];
      expect(bodies.first['name'], 'Bénch');
      // Each is one more than the one before it, but for the first after the
      // warm-up, which on a busy machine is as short as one request: the
      // measured load counts from a number of its own.
      final turns = [for (final body in bodies) body['i']! as int];
      expect(turns, hasLength(greaterThan(2)));
      expect([
        for (var n = 1; n < turns.length; n++)
          if (turns[n] != turns[n - 1] + 1) n,
      ], hasLength(lessThan(2)));
    },
  );

  test('sends the bytes of an upload as they are', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n']),
    );
    final spec = LoadSpec.upload('/api/upload', size: 100);
    final result = await load(server, connections: 1, spec: spec);
    expect(result.errors, 0);
    expect(
      server.requests.first.headers['content-type'],
      'multipart/form-data; boundary=daravel-bench-boundary',
    );
    expect(server.requests.first.bytes, spec.body);
  });

  test('an open loop counts what is due, answered or not', () async {
    final server = await peer(
      // Every tenth request is refused.
      (n) => _Answer([
        n % 10 == 9
            ? 'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n'
            : 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n',
      ]),
    );
    final result = await runOpenLoop(
      server.port,
      const LoadSpec('GET', '/ping'),
      rate: 200,
      connections: 4,
      clientIsolates: 1,
      duration: const Duration(milliseconds: 500),
      warmup: const Duration(milliseconds: 100),
    );
    expect(result.requests + result.shed + result.errors, 100);
    expect(result.errors, 0);
    expect(result.shed, closeTo(10, 1));
    expect(server.accepted, lessThanOrEqualTo(4));
  });

  test('an open loop sends nothing before it is due', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n']),
    );
    final result = await runOpenLoop(
      server.port,
      const LoadSpec('GET', '/ping'),
      rate: 730,
      connections: 4,
      clientIsolates: 1,
      duration: const Duration(milliseconds: 500),
      warmup: const Duration(milliseconds: 100),
    );
    expect(result.errors, 0);
    expect(result.percentile(0), greaterThan(0));
  });

  test('an open loop ends on time when it cannot keep its rate', () async {
    final server = await peer(
      (_) => const _Answer(['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n']),
    );
    final clock = Stopwatch()..start();
    final result = await runOpenLoop(
      server.port,
      const LoadSpec('GET', '/ping'),
      rate: 5e6,
      connections: 2,
      clientIsolates: 1,
      duration: const Duration(milliseconds: 300),
      warmup: const Duration(milliseconds: 20),
      grace: const Duration(milliseconds: 100),
    );
    expect(clock.elapsedMilliseconds, lessThan(1500));
    expect(result.requests + result.errors, 1500000);
  });

  test('an open loop counts what a silent server never answered', () async {
    final server = await peer((_) => const _Answer([]));
    final result = await runOpenLoop(
      server.port,
      const LoadSpec('GET', '/ping'),
      rate: 100,
      connections: 2,
      clientIsolates: 1,
      duration: const Duration(milliseconds: 200),
      warmup: const Duration(milliseconds: 20),
      grace: const Duration(milliseconds: 100),
    ).timeout(const Duration(seconds: 20));
    expect(result.requests, 0);
    expect(result.errors, 20);
  });
}

/// An answer in the [parts] it is written in, a moment apart; with [close]
/// the connection ends after it, with [reset] it breaks off.
final class _Answer {
  const _Answer(this.parts, {this.close = false, this.reset = false});

  final List<String> parts;
  final bool close;
  final bool reset;
}

typedef _Request = ({
  String line,
  Map<String, String> headers,
  String body,
  List<int> bytes,
});

/// A server that reads one request at a time; [early] counts the requests
/// that came before the answer to the one before was written.
final class _Peer {
  _Peer._(this._server);

  static Future<_Peer> start(_Answer Function(int number) answer) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peer = _Peer._(server);
    server.listen((socket) => unawaited(peer._serve(socket, answer)));
    return peer;
  }

  final ServerSocket _server;
  final List<_Request> requests = [];
  int accepted = 0;
  int early = 0;
  int _number = 0;

  int get port => _server.port;

  Future<void> close() => _server.close();

  Future<void> _serve(
    Socket socket,
    _Answer Function(int number) answer,
  ) async {
    accepted++;
    unawaited(socket.done.then<void>((_) {}, onError: (_) {}));
    final buffer = <int>[];
    var answering = false;

    Future<void> write(_Answer answer) async {
      for (var i = 0; i < answer.parts.length; i++) {
        if (i > 0) {
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        // The client may ask again as soon as the last part is written.
        answering = i < answer.parts.length - 1;
        socket.add(ascii.encode(answer.parts[i]));
      }
      if (answer.close) {
        await socket.close();
      }
      if (answer.reset) {
        await socket.flush();
        await Future<void>.delayed(const Duration(milliseconds: 2));
        // SO_LINGER with no time: closing sends a reset, not an end.
        socket.setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            Platform.isLinux ? 13 : 0x80,
            Uint8List.fromList([
              1, 0, 0, 0, //
              if (!Platform.isWindows) ...[0, 0, 0, 0],
            ]),
          ),
        );
        socket.destroy();
      }
    }

    try {
      await for (final data in socket) {
        if (answering) {
          early++;
        }
        buffer.addAll(data);
        final request = _take(buffer);
        if (request == null) {
          continue;
        }
        requests.add(request);
        // Not awaited in the loop, so that an early request is seen.
        unawaited(write(answer(_number++)).catchError((_) {}));
      }
    } on Object {
      // The client closed the connection at the end of its run.
    }
    socket.destroy();
  }

  static _Request? _take(List<int> buffer) {
    final text = latin1.decode(buffer);
    final end = text.indexOf('\r\n\r\n');
    if (end < 0) {
      return null;
    }
    final [line, ...fields] = text.substring(0, end).split('\r\n');
    final headers = {
      for (final field in fields)
        field.substring(0, field.indexOf(':')).toLowerCase(): field
            .substring(field.indexOf(':') + 1)
            .trim(),
    };
    final length = int.parse(headers['content-length'] ?? '0');
    if (buffer.length < end + 4 + length) {
      return null;
    }
    final body = buffer.sublist(end + 4, end + 4 + length);
    buffer.removeRange(0, end + 4 + length);
    return (
      line: line,
      headers: headers,
      body: utf8.decode(body, allowMalformed: true),
      bytes: body,
    );
  }
}
