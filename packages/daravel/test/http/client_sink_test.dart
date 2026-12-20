import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `sink` and `sinkToFile` (#475): a response body streamed to a disk or
/// a file, never held whole in memory.
void main() {
  late Application app;
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('daravel_475');
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .create();
    await app.boot();
  });
  tearDown(() async {
    await app.shutdown();
    temp.deleteSync(recursive: true);
  });

  /// The files left in [temp], by name.
  List<String> leftIn(Directory dir) => [
    for (final e in dir.listSync(recursive: true))
      if (e is File) e.path.substring(dir.path.length + 1),
  ]..sort();

  group('fake', () {
    test('a stub body is written to a disk', () async {
      await app.run(() async {
        final disk = Storage.fake('media');
        final http = Http.fake({
          'cdn.example.com/*': Http.response('%PDF-1.7', 200, {
            'content-type': 'application/pdf',
          }),
        });
        final response = await Http.withToken('t')
            .sink(disk, 'media/a.pdf')
            .get('https://cdn.example.com/a');
        expect(response.status, 200);
        expect(response.bytesWritten, 8);
        expect(response.header('content-type'), 'application/pdf');
        expect(response.body, '');
        expect(await disk.get('media/a.pdf'), '%PDF-1.7');
        http.assertSent((r) => r.header('authorization') == 'Bearer t');
      });
    });

    test('a stream stub is written as it comes', () async {
      await app.run(() async {
        Http.fake({
          '*': Http.response(
            Stream.fromIterable([
              [0, 1, 2],
              [255],
            ]),
          ),
        });
        final file = File('${temp.path}/out.bin');
        final response = await Http.sinkToFile(file)
            .get('https://cdn.example.com/b');
        expect(response.bytesWritten, 4);
        expect(file.readAsBytesSync(), [0, 1, 2, 255]);
        expect(leftIn(temp), ['out.bin']);
      });
    });

    test('a stream stub without a sink is read into the body', () async {
      await app.run(() async {
        Http.fake({
          '*': Http.response(Stream.value(utf8.encode('{"ok":true}')), 201),
        });
        final response = await Http.get('https://h.test/');
        expect(response.status, 201);
        expect(response.json('ok'), isTrue);
        expect(response.bytesWritten, isNull);
      });
    });

    test('a failed response is not written: its body stays readable', () async {
      await app.run(() async {
        final disk = Storage.fake('media');
        await disk.put('kept.pdf', 'old');
        Http.fake({
          '*': Http.response({'error': 'gone'}, 404),
        });
        final response = await Http.sink(
          disk,
          'kept.pdf',
        ).get('https://h.test/');
        expect(response.status, 404);
        expect(response.json('error'), 'gone');
        expect(response.bytesWritten, isNull);
        expect(await disk.get('kept.pdf'), 'old');
      });
    });

    test('maxResponseSize counts what is written', () async {
      await app.run(() async {
        Http.fake({
          '*': (ClientRequest _) =>
              Http.response(Stream.fromIterable([Uint8List(6), Uint8List(6)])),
        });
        final file = File('${temp.path}/big.bin');
        await expectLater(
          Http.sinkToFile(file).maxResponseSize(10).get('https://h.test/big'),
          throwsA(isA<ResponseTooLargeException>()),
        );
        expect(leftIn(temp), isEmpty);
      });
    });

    test('a retried request writes the response that succeeded', () async {
      await app.run(() async {
        final disk = Storage.fake('media');
        Http.fake({
          '*': Http.sequence([
            Http.response('busy', 503),
            Http.response('done'),
          ]),
        });
        final response = await Http.retry(
          2,
          delay: Duration.zero,
        ).sink(disk, 'r.txt').get('https://h.test/');
        expect(response.status, 200);
        expect(await disk.get('r.txt'), 'done');
      });
    });
  });

  group('network', () {
    late HttpServer server;
    // What the server answers; set per test.
    late Future<void> Function(HttpResponse response) answer;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        try {
          await answer(request.response);
        } on Object {
          // The client went away.
        }
      });
    });
    tearDown(() => server.close(force: true));

    String url([String path = '/file']) =>
        'http://127.0.0.1:${server.port}$path';

    test('streams a binary body to a file and to a local disk', () async {
      final bytes = Uint8List.fromList(
        List<int>.generate(1 << 20, (i) => (i * 7) % 256),
      );
      answer = (response) async {
        response.headers.contentType = ContentType.binary;
        response.add(bytes);
        await response.close();
      };
      final file = File('${temp.path}/nested/out.bin');
      final toFile = await HttpClientFactory()
          .request()
          .sinkToFile(file)
          .get(url());
      expect(toFile.bytesWritten, bytes.length);
      expect(toFile.header('content-type'), 'application/octet-stream');
      expect(file.readAsBytesSync(), bytes);

      final disk = LocalDisk('t', '${temp.path}/disk');
      final toDisk = await HttpClientFactory()
          .request()
          .sink(disk, 'a/b.bin')
          .get(url());
      expect(toDisk.bytesWritten, bytes.length);
      expect(await disk.getBytes('a/b.bin'), bytes);
      expect(leftIn(temp), ['disk/a/b.bin', 'nested/out.bin']);
    });

    test('too large a body is aborted and leaves no file', () async {
      for (final declared in [true, false]) {
        answer = (response) async {
          if (declared) {
            response.contentLength = 3 * 1024 * 1024;
          }
          for (var i = 0; i < 3; i++) {
            response.add(Uint8List(1024 * 1024));
            await response.flush();
          }
          await response.close();
        };
        final file = File('${temp.path}/big.bin')..writeAsStringSync('old');
        await expectLater(
          HttpClientFactory()
              .request()
              .maxResponseSize(1024 * 1024)
              .sinkToFile(file)
              .get(url()),
          throwsA(isA<ResponseTooLargeException>()),
        );
        // The file it would have replaced is left as it was.
        expect(file.readAsStringSync(), 'old');
        expect(leftIn(temp), ['big.bin']);
      }
    });

    test('a body slower than the timeout is aborted', () async {
      answer = (response) async {
        response.add([1, 2, 3]);
        await response.flush();
        await Future<void>.delayed(const Duration(seconds: 3));
        await response.close();
      };
      final disk = LocalDisk('t', '${temp.path}/disk');
      await expectLater(
        HttpClientFactory()
            .request()
            .timeout(const Duration(milliseconds: 300))
            .sink(disk, 'slow.bin')
            .get(url()),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.isTimeout,
            'isTimeout',
            isTrue,
          ),
        ),
      );
      expect(leftIn(temp), isEmpty);
    });

    test('a disk that stops reading still times out', () async {
      answer = (response) async {
        response.add(Uint8List(1024));
        await response.flush();
        await Future<void>.delayed(const Duration(seconds: 10));
        await response.close();
      };
      final clock = Stopwatch()..start();
      await expectLater(
        HttpClientFactory()
            .request()
            .timeout(const Duration(milliseconds: 300))
            .sink(_StalledDisk(), 'x.bin')
            .get(url()),
        throwsA(
          isA<ConnectionException>().having(
            (e) => e.isTimeout,
            'isTimeout',
            isTrue,
          ),
        ),
      );
      // The deadline, and the wait for the disk to clean up, no more.
      expect(clock.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('a write that fails is its own error, not a connection one', () async {
      answer = (response) async {
        response.add([1, 2, 3]);
        await response.close();
      };
      // The parent of the target is a file.
      File('${temp.path}/plain').writeAsStringSync('x');
      await expectLater(
        HttpClientFactory()
            .request()
            .sinkToFile(File('${temp.path}/plain/out.bin'))
            .get(url()),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('a failed response is read, not written', () async {
      answer = (response) async {
        response
          ..statusCode = 500
          ..write('{"error":"boom"}');
        await response.close();
      };
      final file = File('${temp.path}/out.bin');
      final response = await HttpClientFactory()
          .request()
          .sinkToFile(file)
          .get(url());
      expect(response.status, 500);
      expect(response.json('error'), 'boom');
      expect(response.bytesWritten, isNull);
      expect(file.existsSync(), isFalse);
    });

    test('the URL in an error is redacted', () async {
      Object? error;
      try {
        await HttpClientFactory()
            .request()
            .sinkToFile(File('${temp.path}/x'))
            .get('http://u:PASS@127.0.0.1:1/f?token=SECRET&page=2');
      } on ConnectionException catch (e) {
        error = e;
      }
      expect('$error', isNot(contains('PASS')));
      expect('$error', isNot(contains('SECRET')));
    });
  });
}

/// A disk whose writes never read their stream.
final class _StalledDisk implements Disk {
  @override
  Future<void> putStream(String path, Stream<List<int>> stream) =>
      Completer<void>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
