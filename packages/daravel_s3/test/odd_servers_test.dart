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

    test('that names places in a circle ends', () async {
      final s3 = await disk((request, _) {
        final at = request.uri.queryParameters['continuation-token'];
        request.response.write(
          page(
            ['a'],
            more:
                '<IsTruncated>true</IsTruncated><NextContinuationToken>'
                '${at == 'A' ? 'B' : 'A'}</NextContinuationToken>',
          ),
        );
      });
      await expectLater(
        s3.allFiles().timeout(const Duration(seconds: 5)),
        s3Error('NextContinuationToken'),
      );
      expect(asked, hasLength(3));
    });

    for (final (name, answer) in const [
      (
        'in a name',
        '<ListBucketResult><Contents><Key>a</Key></Contents><Contents><Key>b',
      ),
      (
        'before its end',
        '<?xml version="1.0"?>\n<ListBucketResult xmlns="http://s3/">'
            '<Contents><Key>a</Key></Contents>',
      ),
    ]) {
      test('that is cut off $name is an error, and nothing is '
          'deleted', () async {
        final s3 = await disk((request, _) => request.response.write(answer));
        await expectLater(s3.allFiles(), s3Error());
        await expectLater(s3.deleteDirectory('old'), s3Error());
        expect(asked, everyElement(startsWith('GET ')));
      });
    }

    test('with a prefix on its names is read as any other', () async {
      final s3 = await disk(
        (request, _) => request.response.write(
          '<s3:ListBucketResult xmlns:s3="http://s3.amazonaws.com/doc/">'
          '<s3:Contents><s3:Key>a</s3:Key></s3:Contents>'
          '</s3:ListBucketResult>',
        ),
      );
      expect(await s3.allFiles(), ['a']);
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

    test('is one with a prefix on its names too', () async {
      final s3 = await disk(
        (request, _) => request.response.write(
          '<s3:Error xmlns:s3="http://s3.amazonaws.com/doc/">'
          '<s3:Code>InternalError</s3:Code>'
          '<s3:Message>We failed.</s3:Message></s3:Error>',
        ),
      );
      await expectLater(s3.move('a', 'c'), s3Error('We failed.'));
      await expectLater(s3.delete('a'), s3Error('We failed.'));
      expect(asked, ['PUT /b/c', 'HEAD /b/a', 'POST /b?delete=']);
    });

    // A move deletes the file for no less than a whole answer that the copy
    // is there.
    for (final (name, answer) in const [
      ('nothing', ''),
      ('the page of a proxy', '<html>Please log in</html>'),
      ('a result that is cut off', '<CopyObjectResult><ETag>&quot;a'),
      ('a result that names no copy', '<CopyObjectResult></CopyObjectResult>'),
      (
        'a result with an error in it',
        '<CopyObjectResult><ETag>"x"</ETag>'
            '<Error><Code>InternalError</Code></Error></CopyObjectResult>',
      ),
      (
        'an ETag in a comment before the result',
        '<!--<ETag>x</ETag>--><CopyObjectResult/>',
      ),
      (
        'an ETag in a comment in the result',
        '<CopyObjectResult><!--<ETag>x</ETag>--></CopyObjectResult>',
      ),
      (
        'an ETag of something else',
        '<CopyObjectResult><Source><ETag>"x"</ETag></Source>'
            '</CopyObjectResult>',
      ),
      (
        'an empty ETag',
        '<CopyObjectResult><ETag>&quot;&quot;</ETag></CopyObjectResult>',
      ),
      (
        'an ETag with a comment in it',
        '<CopyObjectResult><ETag><!--x--></ETag></CopyObjectResult>',
      ),
      (
        'elements that do not close',
        '<CopyObjectResult><Source><ETag>"x"</ETag></CopyObjectResult>',
      ),
      ('an error that is cut off', '<?xml version="1.0"?><s3:Error'),
    ]) {
      test('or $name for a copy: a move keeps the file', () async {
        final s3 = await disk((request, _) => request.response.write(answer));
        await expectLater(s3.move('a', 'c'), s3Error());
        expect(asked, ['PUT /b/c']);
      });
    }

    test('and a whole result, after the blanks of a server that is long '
        'at it, moves the file', () async {
      final s3 = await disk((request, _) {
        if (request.method == 'PUT') {
          request.response.write(
            '<?xml version="1.0" encoding="UTF-8"?>\n   \n'
            '<CopyObjectResult xmlns="http://s3.amazonaws.com/doc/">'
            '<LastModified>2026-12-30T00:00:00Z</LastModified><Owner/>'
            '<ETag>&quot;a&quot;</ETag></CopyObjectResult>\n',
          );
        }
      });
      await s3.move('a', 'c');
      expect(asked, ['PUT /b/c', 'DELETE /b/a']);
    });

    test('of the names that could not be deleted, cut off, is an '
        'error', () async {
      final s3 = await disk((request, _) {
        if (request.method == 'GET') {
          request.response.write(page(['old/a', 'old/b']));
        } else {
          request.response.write('<DeleteResult><Error><Key>old/a</Key>');
        }
      });
      await expectLater(s3.deleteDirectory('old'), s3Error());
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
    /// A server whose first answer to the end of the upload is lost, or is
    /// [first], and that knows nothing of the upload after it: it says so with
    /// [status].
    Future<S3Disk> losing({
      required bool stored,
      int? first,
      int status = 404,
      String none = '<Error><Code>NoSuchUpload</Code></Error>',
    }) => disk((request, body) async {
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
        if (asked.where((line) => line == asked.last).length == 1 &&
            first != 404) {
          if (first == null) {
            (await response.detachSocket(writeHeaders: false)).destroy();
          } else {
            response.statusCode = first;
          }
          return;
        }
        response
          ..statusCode = status
          ..headers.set('x-amz-request-id', 'ABC123')
          ..write(none);
      }
    }, retries: 1);

    Future<void> upload(S3Disk s3) =>
        s3.putStream('a', Stream.value(utf8.encode('012345678')));

    test('is done when the object is there', () async {
      final s3 = await losing(stored: true);
      await upload(s3);
      expect(asked.last, 'HEAD /b/a');
    });

    test('is done when the object is there, and the server says '
        'NoSuchUpload in a 200', () async {
      final s3 = await losing(stored: true, status: 200);
      await upload(s3);
      expect(asked.last, 'HEAD /b/a');
    });

    test('is done when a gateway lost the answer', () async {
      await upload(await losing(stored: true, first: 504));
    });

    for (final none in const [
      '<html><Code>NoSuchUpload</Code></html>',
      '<Error><Code>NoSuchUpload</Code><Mess',
    ]) {
      for (final status in const [200, 404]) {
        test('has failed when the server says $status and $none', () async {
          final s3 = await losing(stored: true, status: status, none: none);
          await expectLater(upload(s3), s3Error());
        });
      }
    }

    test('has the id of the request in its error', () async {
      await expectLater(
        upload(await losing(stored: false)),
        throwsA(
          isA<S3Exception>().having((e) => e.requestId, 'requestId', 'ABC123'),
        ),
      );
    });

    test('has failed when it is not', () async {
      await expectLater(upload(await losing(stored: false)), s3Error());
    });

    // The object of the same bytes is an older one then: the upload was
    // aborted, and what it was to change (its Content-Type) is not changed.
    for (final (name, first) in const [
      ('its first answer was that there is no such upload', 404),
      ('it was refused first, and not begun', 503),
      ('it had failed first', 500),
    ]) {
      test('has failed when $name, whatever object is there', () async {
        final s3 = await losing(stored: true, first: first);
        await expectLater(upload(s3), s3Error('NoSuchUpload'));
        expect(asked, isNot(contains('HEAD /b/a')));
      });
    }
  });
}
