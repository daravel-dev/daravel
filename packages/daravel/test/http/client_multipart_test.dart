import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:mime/mime.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// One part as the test server read it.
typedef _Part = ({Map<String, String> headers, List<int> bytes});

/// What the test server received.
final class _Received {
  _Received(this.headers, this.parts, this.length);

  final HttpHeaders headers;
  final List<_Part> parts;

  /// The bytes of the body.
  final int length;
}

/// `Http.attach` (#492): multipart uploads with streamed file bodies.
void main() {
  late Application app;
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('daravel_492');
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
  });
  tearDown(() async {
    await app.shutdown();
    await deleteTempDirectory(temp);
  });

  File file(String name, List<int> bytes) =>
      File('${temp.path}/$name')..writeAsBytesSync(bytes);

  group('fake', () {
    test('records the parts for assertSent and hasFile', () async {
      await app.run(() async {
        final http = Http.fake({'api.example.com/*': Http.response('ok')});
        final pdf = file('report.pdf', utf8.encode('%PDF-1.7 body'));
        final response = await Http.withToken('t')
            .attach('file', pdf)
            .attach(
              'thumb',
              Uint8List.fromList([1, 2, 3]),
              filename: 'thumb.png',
            )
            .attach('note', 'plain text')
            .attach(
              'log',
              Stream.fromIterable([utf8.encode('a'), utf8.encode('b')]),
              filename: 'log.txt',
              contentType: 'text/x-log',
            )
            .post(
              'https://api.example.com/media',
              form: {'type': 'application/pdf'},
            );
        expect(response.body, 'ok');
        http.assertSent(
          (r) =>
              r.isMultipart &&
              r.hasFile(
                'file',
                contents: '%PDF-1.7 body',
                filename: 'report.pdf',
              ) &&
              r.hasFile('thumb', contents: [1, 2, 3]) &&
              r.hasFile('log', contents: 'ab') &&
              r.data()['type'] == 'application/pdf' &&
              r.data()['note'] == 'plain text',
        );
        final request = http.recorded.single;
        expect(
          request.header('content-type'),
          startsWith('multipart/form-data; boundary='),
        );
        expect(request.header('authorization'), 'Bearer t');
        expect(request.parts.map((p) => p.name), [
          'type',
          'file',
          'thumb',
          'note',
          'log',
        ]);
        final byName = {for (final p in request.parts) p.name: p};
        expect(byName['file']!.contentType, 'application/pdf');
        expect(byName['thumb']!.contentType, 'image/png');
        expect(byName['log']!.contentType, 'text/x-log');
        expect(byName['note']!.filename, isNull);
        expect(byName['note']!.contentType, isNull);
        expect(byName['note']!.isFile, isFalse);
        expect(byName['type']!.text, 'application/pdf');
        // The body as it would be sent.
        final boundary = request
            .header('content-type')!
            .split('boundary=')
            .last;
        expect(request.body, startsWith('--$boundary\r\n'));
        expect(request.body, endsWith('--$boundary--\r\n'));
        expect(
          request.body,
          contains(
            'content-disposition: form-data; name="file"; '
            'filename="report.pdf"\r\ncontent-type: application/pdf\r\n\r\n'
            '%PDF-1.7 body\r\n',
          ),
        );
        expect(request.hasFile('file', filename: 'other.pdf'), isFalse);
        expect(request.hasFile('thumb', contents: [1, 2]), isFalse);
        expect(request.hasFile('log', contents: 'abc'), isFalse);
        expect(request.hasFile('log', contents: 42), isFalse);
        expect(request.hasFile('missing'), isFalse);
      });
    });

    test('json map entries become text parts', () async {
      await app.run(() async {
        final http = Http.fake();
        await Http.attach(
          'file',
          'x',
          filename: 'x.txt',
        ).post('https://h.test/u', json: {'kind': 'doc', 'n': 2, 'skip': null});
        expect(http.recorded.single.data(), {
          'kind': 'doc',
          'n': '2',
          'file': isA<ClientPart>(),
        });
      });
    });

    test('nested json values become JSON text parts', () async {
      await app.run(() async {
        final http = Http.fake();
        await Http.attach('f', 'x', filename: 'x.txt').post(
          'https://h.test/u',
          json: {
            'meta': {
              'a': 1,
              'b': [true, null],
            },
            'ids': [1, 2],
            'flag': false,
          },
        );
        expect(http.recorded.single.data(), {
          'meta': '{"a":1,"b":[true,null]}',
          'ids': '[1,2]',
          'flag': 'false',
          'f': isA<ClientPart>(),
        });
      });
    });

    test(
      'a body or a JSON list with attachments is an ArgumentError',
      () async {
        await app.run(() async {
          Http.fake();
          expect(
            () => Http.attach('f', 'x').post('https://h.test/', body: 'raw'),
            throwsArgumentError,
          );
          expect(
            () => Http.attach('f', 'x').post('https://h.test/', json: [1]),
            throwsArgumentError,
          );
        });
      },
    );
  });

  group('attach refuses', () {
    test('contents of another type, a negative length, a header break', () {
      final request = HttpClientFactory().request();
      expect(() => request.attach('f', 42), throwsArgumentError);
      expect(
        () => request.attach('f', const Stream<List<int>>.empty(), length: -1),
        throwsRangeError,
      );
      expect(
        () => request.attach('f', 'x', contentType: 'text/plain\r\nX-Evil: 1'),
        throwsArgumentError,
      );
      expect(
        () => request.attach('f', 'x', headers: {'x-a': 'b\nc'}),
        throwsArgumentError,
      );
      expect(
        () => request.attach('f', 'x', headers: {'bad name': 'v'}),
        throwsArgumentError,
      );
      // The part's own headers come from name, filename and contentType.
      for (final name in ['Content-Disposition', 'content-type']) {
        expect(
          () => request.attach('f', 'x', headers: {name: 'v'}),
          throwsArgumentError,
          reason: name,
        );
      }
    });
  });

  group('network', () {
    late HttpServer server;
    late List<_Received> received;
    // Each request's body waits on this before it is read.
    late Completer<void> readGate;
    var status = 200;

    setUp(() async {
      received = [];
      readGate = Completer<void>()..complete();
      status = 200;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      Future<void> serve(HttpRequest request) async {
        await readGate.future;
        final type = request.headers.contentType;
        final boundary = type?.parameters['boundary'];
        final parts = <_Part>[];
        var length = 0;
        if (boundary != null) {
          final counted = request.map<List<int>>((chunk) {
            length += chunk.length;
            return chunk;
          });
          await for (final part in counted.transform(
            MimeMultipartTransformer(boundary),
          )) {
            // Without copying: the streamed test sends 64 MiB.
            final bytes = BytesBuilder(copy: false);
            await for (final chunk in part) {
              bytes.add(chunk);
            }
            parts.add((headers: part.headers, bytes: bytes.takeBytes()));
          }
        } else {
          await request.drain<void>();
        }
        received.add(_Received(request.headers, parts, length));
        request.response.statusCode = status;
        await request.response.close();
      }

      // A client that gives up mid-body fails the parser's streams too.
      server.listen(
        (request) => runZonedGuarded(
          () => serve(request),
          (error, _) => expect(error, isA<IOException>()),
        ),
      );
    });
    tearDown(() => server.close(force: true));

    String url([String path = '/upload']) =>
        'http://127.0.0.1:${server.port}$path';

    test('sends the parts with an exact Content-Length', () async {
      final big = List<int>.generate(300000, (i) => i % 251);
      final response = await HttpClientFactory()
          .request()
          .attach('file', file('big.bin', big))
          .attach('bytes', [9, 8, 7], filename: 'b.bin')
          .attach(
            'stream',
            Stream.fromIterable([
              [1, 2],
              [3],
            ]),
            filename: 's.bin',
            length: 3,
          )
          .post(url(), form: {'caption': 'héllo'});
      expect(response.status, 200);
      final got = received.single;
      expect(got.headers.contentLength, got.length);
      expect(got.headers.value('transfer-encoding'), isNull);
      expect(got.parts.map((p) => p.headers['content-disposition']), [
        'form-data; name="caption"',
        'form-data; name="file"; filename="big.bin"',
        'form-data; name="bytes"; filename="b.bin"',
        'form-data; name="stream"; filename="s.bin"',
      ]);
      expect(utf8.decode(got.parts[0].bytes), 'héllo');
      expect(got.parts[1].bytes, big);
      expect(got.parts[1].headers['content-type'], 'application/octet-stream');
      expect(got.parts[2].bytes, [9, 8, 7]);
      expect(got.parts[3].bytes, [1, 2, 3]);
    });

    test('a stream without a length is sent chunked', () async {
      await HttpClientFactory()
          .request()
          .attach(
            'stream',
            Stream.fromIterable([utf8.encode('abc'), utf8.encode('def')]),
            filename: 's.txt',
          )
          .post(url());
      final got = received.single;
      expect(got.headers.contentLength, -1);
      expect(got.headers.value('transfer-encoding'), 'chunked');
      expect(utf8.decode(got.parts.single.bytes), 'abcdef');
    });

    test('a file name goes as UTF-8; only ", CR and LF are encoded', () async {
      await HttpClientFactory()
          .request()
          .attach('the "file"', 'x', filename: 'résumé 100%.pdf')
          .post(url());
      // Raw UTF-8 on the wire, which package:mime reads as UTF-8.
      final header =
          received.single.parts.single.headers['content-disposition'];
      expect(
        header,
        'form-data; name="the %22file%22"; filename="résumé 100%.pdf"',
      );
    });

    test('names and file names are escaped, not broken into headers', () async {
      await HttpClientFactory()
          .request()
          .attach('a"b\r\nX-Evil: 1', 'v', filename: 'f"\r\n.txt')
          .post(url());
      expect(
        received.single.parts.single.headers['content-disposition'],
        'form-data; name="a%22b%0D%0AX-Evil: 1"; filename="f%22%0D%0A.txt"',
      );
      expect(received.single.parts.single.headers['x-evil'], isNull);
    });

    test('a stream that gives another length than it said fails', () async {
      for (final (given, chunks) in [
        (
          5,
          [
            [1, 2, 3],
          ],
        ),
        (
          2,
          [
            [1, 2, 3],
          ],
        ),
      ]) {
        await expectLater(
          HttpClientFactory()
              .request()
              .attach(
                'f',
                Stream.fromIterable(chunks),
                filename: 'f',
                length: given,
              )
              .post(url()),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('[f] gave'),
            ),
          ),
        );
      }
    });

    test('an error of the body is its own, not a connection one', () async {
      Stream<List<int>> failing() async* {
        yield [1, 2, 3];
        throw const FileSystemException('disk gone', '/data/f.bin');
      }

      await expectLater(
        HttpClientFactory()
            .request()
            .attach('f', failing(), filename: 'f.bin')
            .post(url()),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            'disk gone',
          ),
        ),
      );
    });

    test('a file that cannot be read fails before connecting', () async {
      await expectLater(
        HttpClientFactory()
            .request()
            .attach('f', File('${temp.path}/missing.bin'))
            .post(url()),
        throwsA(isA<FileSystemException>()),
      );
      expect(received, isEmpty);
    });

    test('a file whose length nobody answers ends with the timeout or the '
        'cancel, and is no failure of the service', () async {
      final factory = HttpClientFactory();
      addTearDown(factory.close);
      PendingRequest upload(Duration timeout) => factory
          .request()
          .timeout(timeout)
          .breaker(failures: 1, share: 0)
          .attach('f', _StalledFile(), filename: 'f.bin');
      await expectLater(
        upload(const Duration(milliseconds: 50))
            .post(url())
            .timeout(const Duration(seconds: 5)),
        throwsA(
          isA<ConnectionException>()
              .having((e) => e.isTimeout, 'isTimeout', isTrue)
              .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isFalse),
        ),
      );
      final token = CancellationToken();
      final cancelled = expectLater(
        token
            .run(() => upload(const Duration(seconds: 30)).post(url()))
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<OperationCancelledException>()),
      );
      token.cancel();
      await cancelled;
      // Nor when the time was up before anybody asked.
      for (var i = 0; i < 2; i++) {
        await expectLater(
          upload(Duration.zero).post(url()),
          throwsA(
            isA<ConnectionException>().having((e) => e.isTimeout, 'time', true),
          ),
        );
      }
      expect(received, isEmpty);
    });

    test(
      'a file that grows while it is sent goes as it was measured',
      () async {
        final log = file('app.log', utf8.encode('one\n'));
        final response = await HttpClientFactory()
            .request()
            .attach('f', _GrowingFile(log))
            .post(url());
        expect(response.status, status);
        expect(utf8.decode(received.single.parts.single.bytes), 'one\n');
        expect(log.readAsStringSync(), 'one\ntwo\n');
      },
    );

    test('also when another request has measured it meanwhile', () async {
      final log = file('app.log', utf8.encode('one\n'));
      final factory = HttpClientFactory();
      addTearDown(factory.close);
      final upload = factory.request().attach('f', _GrowingFile(log));
      // Both measure the file before either has a connection.
      await Future.wait([upload.post(url()), upload.post(url())]);
      expect(
        received.map((r) => utf8.decode(r.parts.single.bytes)),
        unorderedEquals(['one\n', 'one\ntwo\n']),
      );
    });

    test('a file is sent again on retry, a stream is not', () async {
      status = 500;
      final response = await HttpClientFactory(sleep: (_) async {})
          .request()
          .retry(3)
          .attach('f', file('r.txt', utf8.encode('again')))
          .post(url());
      expect(response.status, 500);
      expect(received, hasLength(3));
      expect(
        received.map((r) => utf8.decode(r.parts.single.bytes)),
        everyElement('again'),
      );
      received.clear();
      final once = await HttpClientFactory(sleep: (_) async {})
          .request()
          .retry(3)
          .attach('f', Stream.value(utf8.encode('once')), filename: 'o.txt')
          .post(url());
      expect(once.status, 500);
      expect(received, hasLength(1));
    });

    test('the body is streamed: the source waits for the server', () async {
      const chunk = 64 * 1024;
      const chunks = 1024; // 64 MiB in all
      var produced = 0;
      Stream<List<int>> source() async* {
        final bytes = Uint8List(chunk);
        for (var i = 0; i < chunks; i++) {
          produced += chunk;
          yield bytes;
        }
      }

      readGate = Completer<void>();
      final sending = HttpClientFactory()
          .request()
          .timeout(const Duration(minutes: 1))
          .attach('big', source(), filename: 'big.bin', length: chunk * chunks)
          .post(url());
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // The server reads nothing yet: the client holds at most socket
      // buffers' worth, not the 64 MiB.
      expect(produced, lessThan(32 * 1024 * 1024));
      readGate.complete();
      final response = await sending;
      expect(response.status, 200);
      expect(produced, chunk * chunks);
      expect(received.single.parts.single.bytes, hasLength(chunk * chunks));
      expect(received.single.headers.contentLength, received.single.length);
    });

    test('a server that does not read times the upload out', () async {
      readGate = Completer<void>();
      addTearDown(() {
        if (!readGate.isCompleted) {
          readGate.complete();
        }
      });
      Stream<List<int>> endless() async* {
        final bytes = Uint8List(64 * 1024);
        while (true) {
          yield bytes;
        }
      }

      await expectLater(
        HttpClientFactory()
            .request()
            .timeout(const Duration(milliseconds: 400))
            .attach('f', endless(), filename: 'f')
            .post(url()),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.isTimeout,
            'isTimeout',
            isTrue,
          ),
        ),
      );
    });

    test('a connection failure shows the URL redacted', () async {
      Object? error;
      try {
        await HttpClientFactory()
            .request()
            .attach('f', 'x', filename: 'x')
            .post('http://user:PASS@127.0.0.1:1/p?token=SECRET&page=2');
      } on ConnectionException catch (e) {
        error = e;
      }
      expect('$error', isNot(contains('PASS')));
      expect('$error', isNot(contains('SECRET')));
      expect('$error', contains('page=2'));
    });
  });
}

/// A file on a disk that does not answer.
final class _StalledFile implements File {
  @override
  String get path => 'f.bin';

  @override
  Future<int> length() => Completer<int>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A log that gets another line after its length was asked for.
final class _GrowingFile implements File {
  _GrowingFile(this.file);

  final File file;

  @override
  String get path => file.path;

  @override
  Future<int> length() async {
    final length = file.lengthSync();
    file.writeAsStringSync('two\n', mode: FileMode.append);
    return length;
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
