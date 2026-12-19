import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

/// Every [ConnectionException] from S3 carries the method and whether the
/// request may have reached the server: false only while the connection
/// was still being opened.
void main() {
  const signer = SigV4Signer(
    accessKey: 'AKID',
    secretKey: 'secret',
    region: 'us-east-1',
  );

  S3Client client(String endpoint, {int retries = 0}) => S3Client(
    signer: signer,
    bucket: 'b',
    endpoint: endpoint,
    pathStyle: true,
    retries: retries,
    retryDelay: Duration.zero,
    timeout: const Duration(milliseconds: 300),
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
  }) => isA<ConnectionException>()
      .having((e) => e.method, 'method', method)
      .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', sent)
      .having((e) => e.isTimeout, 'isTimeout', timeout);

  test('refused before the request opened: not sent', () async {
    // Nothing listens on port 1: refused at once.
    final s3 = client('http://127.0.0.1:1');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: [1])),
      fields(method: 'PUT', sent: false),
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
    final port = await serve(
      (socket) => socket.listen((_) => socket.destroy()),
    );
    final s3 = client('http://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: [1])),
      fields(method: 'PUT', sent: true),
    );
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
    // 16 MiB outgrows the socket buffers, so the write itself fails.
    final port = await serve(
      (socket) => socket.listen((_) => socket.destroy(), onError: (_) {}),
    );
    final s3 = client('http://127.0.0.1:$port');
    addTearDown(s3.close);
    expect(
      await failure(s3.send('PUT', 'k', body: List.filled(16 << 20, 1))),
      fields(method: 'PUT', sent: true),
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
