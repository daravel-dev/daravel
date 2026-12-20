import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

/// Every [ConnectionException] from S3 carries the method and whether the
/// request may have reached the server: false only when no attempt of the
/// call got past opening its connection.
void main() {
  const signer = SigV4Signer(
    accessKey: 'AKID',
    secretKey: 'secret',
    region: 'us-east-1',
  );

  /// The timeout of a client whose attempt must be refused, not time out:
  /// Windows retries a connection to a closed loopback port for about two
  /// seconds before it refuses it, where Linux and macOS refuse at once.
  const refusal = Duration(seconds: 15);

  S3Client client(
    String endpoint, {
    int retries = 0,
    Duration timeout = const Duration(milliseconds: 300),
  }) => S3Client(
    signer: signer,
    bucket: 'b',
    endpoint: endpoint,
    pathStyle: true,
    retries: retries,
    retryDelay: Duration.zero,
    timeout: timeout,
  );

  /// A server that hands each connection to [onSocket].
  Future<int> serve(void Function(Socket socket) onSocket) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen(onSocket);
    return server.port;
  }

  Future<ConnectionException> failure(Future<Object?> call) async {
    try {
      await call;
    } on ConnectionException catch (e) {
      return e;
    }
    fail('no ConnectionException');
  }

  Matcher fields({
    required String method,
    required bool sent,
    bool timeout = false,
    String? arm,
  }) => isA<ConnectionException>()
      .having((e) => e.method, 'method', method)
      .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', sent)
      .having((e) => e.isTimeout, 'isTimeout', timeout)
      .having((e) => e.message, 'message', startsWith(arm ?? ''));

  /// A client whose attempts connect, in turn, as [plan] says: `drop` to
  /// a server that reads the request and closes the connection, `refuse`
  /// to a port nobody listens on, `stall` never. It retries once per
  /// further step, without delay, and times out after [timeout] ([refusal]
  /// when a step is `refuse`).
  Future<S3Client> planned(
    List<String> plan, {
    Duration timeout = const Duration(milliseconds: 300),
  }) async {
    final port = await serve(
      (socket) => socket.listen((_) => socket.destroy(), onError: (_) {}),
    );
    var attempt = 0;
    final s3 = S3Client(
      signer: signer,
      bucket: 'b',
      endpoint: 'http://127.0.0.1:$port',
      pathStyle: true,
      retries: plan.length - 1,
      retryDelay: Duration.zero,
      timeout: timeout,
      httpClient: () => HttpClient()
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            switch (plan[attempt++]) {
              'drop' => Socket.startConnect(InternetAddress.loopbackIPv4, port),
              'refuse' => Socket.startConnect(InternetAddress.loopbackIPv4, 1),
              _ => Future.value(
                ConnectionTask.fromSocket(Completer<Socket>().future, () {}),
              ),
            },
    );
    addTearDown(s3.close);
    return s3;
  }

  test('refused before the request opened: not sent', () async {
    // Nothing listens on port 1: refused.
    final s3 = client('http://127.0.0.1:1', timeout: refusal);
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: [1])),
      fields(method: 'PUT', sent: false, arm: 'Could not reach'),
    );
  });

  test('a handshake that stalls times out before the request opened', () async {
    // TLS never completes, so openUrl itself is late.
    final port = await serve((socket) => socket.listen((_) {}));
    final s3 = client('https://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('DELETE', 'k')),
      fields(method: 'DELETE', sent: false, timeout: true),
    );
  });

  test('dropped after the request opened: it may have been sent', () async {
    // The whole request is read; the answer never starts.
    final port = await serve(
      (socket) => socket.listen((_) => socket.destroy()),
    );
    final s3 = client('http://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: [1])),
      fields(method: 'PUT', sent: true, arm: 'HTTP error for'),
    );
  });

  group('an earlier attempt that opened makes the call sent', () {
    test('then refused', () async {
      final s3 = await planned(['drop', 'refuse'], timeout: refusal);
      expect(
        await failure(s3.send('POST', 'k', body: [1])),
        fields(method: 'POST', sent: true, arm: 'Could not reach'),
      );
    });

    test('then a connection that never opens', () async {
      final s3 = await planned(['drop', 'stall']);
      expect(
        await failure(s3.send('POST', 'k', body: [1])),
        fields(method: 'POST', sent: true, timeout: true),
      );
    });

    test('refused, then dropped after it opened', () async {
      final s3 = await planned(['refuse', 'drop'], timeout: refusal);
      expect(
        await failure(s3.send('POST', 'k', body: [1])),
        fields(method: 'POST', sent: true, arm: 'HTTP error for'),
      );
    });

    test('no attempt opened: not sent', () async {
      final s3 = await planned(['refuse', 'refuse'], timeout: refusal);
      expect(
        await failure(s3.send('POST', 'k', body: [1])),
        fields(method: 'POST', sent: false, arm: 'Could not reach'),
      );
    });
  });

  test('no answer after the request opened: it may have been sent', () async {
    final port = await serve((socket) => socket.listen((_) {}));
    final s3 = client('http://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('POST', 'k')),
      fields(method: 'POST', sent: true, timeout: true),
    );
  });

  test('reset while the body is written: it may have been sent', () async {
    // The server reads 64 KiB of a 16 MiB body and closes with the rest
    // unread, which resets the connection: the write itself fails (the
    // SocketException arm), not the wait for an answer.
    final port = await serve((socket) {
      var read = 0;
      socket.listen((chunk) {
        read += chunk.length;
        if (read >= 64 << 10) {
          socket.destroy();
        }
      }, onError: (_) {});
    });
    final s3 = client('http://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: List.filled(16 << 20, 1))),
      fields(method: 'PUT', sent: true, arm: 'Could not reach'),
    );
  });

  group('the body', () {
    void answer(Socket socket, {required bool cut, String status = '200 OK'}) {
      socket.listen((_) async {
        socket
          ..write('HTTP/1.1 $status\r\nContent-Length: 100\r\n\r\n')
          ..add(List.filled(10, 1));
        await socket.flush();
        if (cut) {
          socket.destroy();
        }
      });
    }

    test('cut off: it was sent', () async {
      final port = await serve((socket) => answer(socket, cut: true));
      final s3 = client('http://127.0.0.1:$port');
      addTearDown(s3.close);
      expect(
        await failure(s3.send('POST', 'k')),
        fields(method: 'POST', sent: true),
      );
    });

    test('gone quiet: it was sent', () async {
      final port = await serve((socket) => answer(socket, cut: false));
      final s3 = client('http://127.0.0.1:$port');
      addTearDown(s3.close);
      expect(
        await failure(s3.send('PUT', 'k')),
        fields(method: 'PUT', sent: true, timeout: true),
      );
    });

    test('of an error answer, cut off: it was sent', () async {
      final port = await serve(
        (socket) => answer(socket, cut: true, status: '404 Not Found'),
      );
      final s3 = client('http://127.0.0.1:$port');
      addTearDown(s3.close);
      expect(
        await failure(s3.send('DELETE', 'k')),
        fields(method: 'DELETE', sent: true),
      );
    });

    test('of a 503 drained before a retry, cut off: it was sent', () async {
      final port = await serve(
        (socket) => answer(socket, cut: true, status: '503 Slow Down'),
      );
      final s3 = client('http://127.0.0.1:$port', retries: 1);
      addTearDown(s3.close);
      expect(
        await failure(s3.send('PUT', 'k')),
        fields(method: 'PUT', sent: true),
      );
    });

    test('read through the disk names GET', () async {
      final port = await serve((socket) => answer(socket, cut: true));
      final s3 = client('http://127.0.0.1:$port');
      addTearDown(s3.close);
      expect(
        await failure(S3Disk('s3', s3).getBytes('k')),
        fields(method: 'GET', sent: true),
      );
    });
  });
}
