import 'dart:io';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

void main() {
  const signer = SigV4Signer(
    accessKey: 'AKID',
    secretKey: 'secret',
    region: 'us-east-1',
  );

  S3Client client(String endpoint, {int retries = 0}) {
    final client = S3Client(
      signer: signer,
      bucket: 'b',
      endpoint: endpoint,
      pathStyle: true,
      retries: retries,
      retryDelay: Duration.zero,
      timeout: const Duration(seconds: 15),
    );
    addTearDown(client.close);
    return client;
  }

  test('a server without TLS at an https endpoint is a '
      'ConnectionException', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) => request.response.close(), onError: (_) {});
    await expectLater(
      client('https://127.0.0.1:${server.port}').putObject('a', [1]),
      throwsA(
        isA<ConnectionException>().having(
          (e) => e.mayHaveBeenSent,
          'mayHaveBeenSent',
          isFalse,
        ),
      ),
    );
  });

  test('an IPv6 address is signed as it is sent', () {
    final headers = signer.sign(
      method: 'GET',
      uri: client('http://[::1]:9000').uri('a'),
      now: DateTime.utc(2026),
    );
    // dart:io sends `Host: [::1]:9000`.
    expect(headers['host'], '[::1]:9000');
  });
}
