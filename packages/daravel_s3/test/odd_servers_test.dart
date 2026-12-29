import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel_s3/daravel_s3.dart';
import 'package:test/test.dart';

/// Servers that only resemble S3, and what stands between them and the
/// application: a call that did not do what it was asked for says so.
void main() {
  /// What the server got, as `GET /b?list-type=2`.
  late List<String> asked;

  /// A disk on a server that gives each request to [answer].
  Future<S3Disk> disk(
    FutureOr<void> Function(HttpRequest request, String body) answer, {
    int retries = 0,
  }) async {
    asked = [];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      asked.add('${request.method} ${request.uri}');
      final body = await latin1.decodeStream(request);
      await answer(request, body);
      await request.response.close();
    });
    final client = S3Client(
      signer: const SigV4Signer(
        accessKey: 'AKID',
        secretKey: 'secret',
        region: 'us-east-1',
      ),
      bucket: 'b',
      endpoint: 'http://127.0.0.1:${server.port}',
      pathStyle: true,
      retries: retries,
      retryDelay: Duration.zero,
      timeout: const Duration(seconds: 15),
    );
    addTearDown(client.close);
    return S3Disk('s3', client, partSize: 4);
  }

  String page(List<String> keys, {String more = ''}) =>
      '<ListBucketResult>'
      '${[for (final key in keys) '<Contents><Key>$key</Key></Contents>'].join()}'
      '$more</ListBucketResult>';

  Matcher s3Error([String? words]) => throwsA(
    isA<S3Exception>().having(
      (e) => e.message,
      'message',
      words == null ? isNotEmpty : contains(words),
    ),
  );

  group('a listing', () {
    test('that goes on without saying where is an error, not the first '
        'thousand', () async {
      // The answer of the first version of the call (`NextMarker`).
      final s3 = await disk(
        (request, _) => request.response.write(
          page([
            'a',
            'b',
          ], more: '<IsTruncated>true</IsTruncated><NextMarker>b</NextMarker>'),
        ),
      );
      await expectLater(s3.allFiles(), s3Error('NextContinuationToken'));
    });

    test('that names the same place again ends', () async {
      final s3 = await disk(
        (request, _) => request.response.write(
          page(
            ['a', 'b'],
            more:
                '<IsTruncated>true</IsTruncated>'
                '<NextContinuationToken>t</NextContinuationToken>',
          ),
        ),
      );
      await expectLater(
        s3.allFiles().timeout(const Duration(seconds: 5)),
        s3Error('NextContinuationToken'),
      );
      expect(asked, hasLength(2));
    });

    test('that is a page of something else is not an empty one', () async {
      final s3 = await disk(
        (request, _) => request.response.write('<html>Please log in</html>'),
      );
      await expectLater(s3.files(), s3Error());
      await expectLater(s3.deleteDirectory('old'), s3Error());
    });
  });

  group('an error in a 200', () {
    const failed =
        '<?xml version="1.0"?>\n<Error xmlns="http://s3.amazonaws.com/doc/">'
        '<Code>InternalError</Code><Message>We failed.</Message></Error>';

    test('of a delete is one', () async {
      final s3 = await disk((request, _) {
        if (request.method == 'POST') {
          request.response.write(failed);
        }
      });
      await expectLater(s3.delete('a'), s3Error('We failed.'));
    });

    test('of a copy is one, and a move keeps the file', () async {
      final s3 = await disk((request, _) => request.response.write(failed));
      await expectLater(s3.move('a', 'c'), s3Error('We failed.'));
      expect(asked, ['PUT /b/c']);
    });
  });

  test('a redirect is an error, not the page it leads to', () async {
    final s3 = await disk((request, _) {
      if (request.uri.path == '/login') {
        request.response.write('<html>Please log in</html>');
      } else {
        request.response
          ..statusCode = 302
          ..headers.set('location', '/login');
      }
    });
    await expectLater(s3.get('a.txt'), s3Error('302'));
    await expectLater(s3.exists('a.txt'), s3Error('302'));
    expect(asked, ['GET /b/a.txt', 'HEAD /b/a.txt']);
  });

  for (final status in [408, 429]) {
    test('$status is sent again, as S3 says 503', () async {
      final s3 = await disk((request, _) {
        if (asked.length < 3) {
          request.response.statusCode = status;
        }
      }, retries: 3);
      await s3.put('a', 'x');
      expect(asked, hasLength(3));
    });
  }

  group('the end of a multipart upload that is sent again', () {
    /// A server whose first answer to the end of the upload is lost, and that
    /// knows nothing of the upload after it.
    Future<S3Disk> losing({required bool stored}) =>
        disk((request, body) async {
          // ignore: close_sinks (disk() closes it)
          final response = request.response;
          final query = request.uri.queryParameters;
          if (request.method == 'HEAD') {
            if (!stored) {
              response.statusCode = 404;
              return;
            }
            final parts = [
              for (final part in ['0123', '4567', '8'])
                ...md5.convert(utf8.encode(part)).bytes,
            ];
            response.headers.set('etag', '"${md5.convert(parts)}-3"');
          } else if (query.containsKey('partNumber')) {
            response.headers.set('etag', '"${md5.convert(utf8.encode(body))}"');
          } else if (query.containsKey('uploads')) {
            response.write('<R><UploadId>u</UploadId></R>');
          } else if (request.method == 'POST') {
            if (asked.where((line) => line == asked.last).length == 1) {
              (await response.detachSocket(writeHeaders: false)).destroy();
              return;
            }
            response
              ..statusCode = 404
              ..write('<Error><Code>NoSuchUpload</Code></Error>');
          }
        }, retries: 1);

    Future<void> upload(S3Disk s3) =>
        s3.putStream('a', Stream.value(utf8.encode('012345678')));

    test('is done when the object is there', () async {
      final s3 = await losing(stored: true);
      await upload(s3);
      expect(asked.last, 'HEAD /b/a');
    });

    test('has failed when it is not', () async {
      await expectLater(upload(await losing(stored: false)), s3Error());
    });
  });
}
