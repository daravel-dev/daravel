import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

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
    await deleteTempDirectory(temp);
  });

  /// The files left in [dir], by path, with `/` between the parts on every
  /// system: the listing has `\` on Windows, where a Storage path is still
  /// `a/b.bin`.
  List<String> leftIn(Directory dir) => [
    for (final e in dir.listSync(recursive: true))
      if (e is File) p.split(p.relative(e.path, from: dir.path)).join('/'),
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

    test(
      'an answer that fails at once leaves no file and its own error',
      () async {
        await app.run(() async {
          Http.fake({
            '*': (ClientRequest request) =>
                Http.response(Stream<List<int>>.error(StateError('cut'))),
          });
          // Some fail before their file is open: three at a time, often enough.
          await Future.wait([
            for (var lane = 0; lane < 3; lane++)
              () async {
                for (var i = 0; i < 300; i++) {
                  await expectLater(
                    Http.sinkToFile(File('${temp.path}/$lane-$i.bin'))
                        .get('https://h.test/a'),
                    throwsA(isNot(isA<FileSystemException>())),
                  );
                }
              }(),
          ]);
          expect(leftIn(temp), isEmpty);
        });
      },
    );

    test('a file that somebody else has open goes when they let it', () async {
      await app.run(() async {
        Http.fake({
          '*': (ClientRequest request) =>
              Http.response(Stream<List<int>>.error(StateError('cut'))),
        });
        final file = File('${temp.path}/a.bin');
        final held = <_Held>[];
        await IOOverrides.runZoned(
          () => expectLater(
            Http.sinkToFile(file).get('https://h.test/a'),
            throwsA(isNot(isA<FileSystemException>())),
          ),
          createFile: (path) {
            held.add(_Held(Zone.root.run(() => File(path))));
            return held.last;
          },
        );
        expect(
          [
            for (final file in held)
              if (file._tries > 0) file._tries,
          ],
          [5],
        );
        expect(leftIn(temp), isEmpty);
      });
    });

    test('a file that cannot be looked for goes too, and the error is that of '
        'the download', () async {
      await app.run(() async {
        Http.fake({'*': Http.response('a body')});
        final file = File('${temp.path}/a.bin');
        await IOOverrides.runZoned(
          () => expectLater(
            Http.sinkToFile(file).get('https://h.test/a'),
            throwsA(
              isA<FileSystemException>().having(
                (error) => error.message,
                'message',
                'disk full',
              ),
            ),
          ),
          createFile: (path) =>
              _Held(Zone.root.run(() => File(path)), isHidden: true),
        );
        expect(leftIn(temp), isEmpty);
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

    test('the socket is not read while the sink lags behind', () async {
      const chunk = 64 * 1024;
      var sent = 0;
      answer = (response) async {
        for (var i = 0; i < 1024; i++) {
          response.add(Uint8List(chunk));
          // Waits while the socket is full.
          await response.flush();
          sent += chunk;
        }
        await response.close();
      };
      final disk = _SlowDisk();
      final download = HttpClientFactory()
          .request()
          .timeout(const Duration(minutes: 1))
          .maxResponseSize(null)
          .sink(disk, 'slow.bin')
          .get(url());
      await Future<void>.delayed(const Duration(seconds: 1));
      // About 20 chunks written in a second; socket buffers hold some
      // megabytes more, not the 64 MiB the server would send.
      expect(disk.written, lessThan(4 * 1024 * 1024));
      expect(sent, lessThan(32 * 1024 * 1024));
      disk.slow = false;
      final response = await download;
      expect(response.bytesWritten, 1024 * chunk);
      expect(disk.written, 1024 * chunk);
    });

    group('a sink that fails or stalls closes the connection', () {
      late ServerSocket upstream;
      late Completer<void> closed;

      // Answers 200 with a chunked body that never ends, and completes
      // [closed] when the client closes or resets the connection.
      setUp(() async {
        closed = Completer<void>();
        upstream = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        upstream.listen((socket) {
          socket.done.ignore();
          Timer? writer;
          var answered = false;
          void end() {
            writer?.cancel();
            if (!closed.isCompleted) {
              closed.complete();
            }
          }

          socket.listen(
            (data) {
              if (!answered && latin1.decode(data).contains('\r\n\r\n')) {
                answered = true;
                socket.write(
                  'HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n',
                );
                final chunk = '4000\r\n${'y' * 0x4000}\r\n';
                writer = Timer.periodic(const Duration(milliseconds: 1), (_) {
                  try {
                    socket.write(chunk);
                  } on Object {
                    end();
                  }
                });
              }
            },
            onDone: end,
            onError: (Object _) => end(),
            cancelOnError: true,
          );
        });
      });
      tearDown(() => upstream.close());

      Future<ClientResponse> download(Disk disk, {Duration? timeout}) =>
          HttpClientFactory()
              .request()
              .timeout(timeout ?? const Duration(seconds: 30))
              .maxResponseSize(null)
              .sink(disk, 'f.bin')
              .get('http://127.0.0.1:${upstream.port}/f');

      Matcher fileSystem(String message) => throwsA(
        isA<FileSystemException>().having((e) => e.message, 'message', message),
      );

      test('a disk that fails mid-body: raw error, no temp file', () async {
        final root = Directory('${temp.path}/disk');
        await expectLater(
          download(_FailingDisk(LocalDisk('t', root.path), 1 << 20)),
          fileSystem('No space left on device'),
        );
        await closed.future.timeout(const Duration(seconds: 5));
        expect(leftIn(temp), isEmpty);
      });

      test('a disk that fails before reading', () async {
        await expectLater(download(_RefusingDisk()), fileSystem('denied'));
        await closed.future.timeout(const Duration(seconds: 5));
      });

      test('a disk that throws once it reads: its error, and none later when '
          'the deadline passes or the work is cancelled', () async {
        final uncaught = <Object>[];
        final met = Completer<Object>();
        final token = CancellationToken();
        final reading = runZonedGuarded(
          () => token
              .run(
                () => download(
                  _ThrowingDisk(),
                  timeout: const Duration(milliseconds: 300),
                ),
              )
              .then<void>((_) => met.complete('no error'))
              .onError((Object error, _) => met.complete(error)),
          (error, _) => uncaught.add(error),
        );
        unawaited(reading);
        expect(
          await met.future,
          isA<FileSystemException>().having((e) => e.message, 'm', 'denied'),
        );
        token.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(uncaught, isEmpty);
      });

      test('a disk that reads only after the deadline gets it', () async {
        final disk = _LateDisk();
        await expectLater(
          download(disk, timeout: const Duration(milliseconds: 200)),
          throwsA(isA<ConnectionException>()),
        );
        await closed.future.timeout(const Duration(seconds: 5));
        // It read the timeout, not the body.
        expect(await disk.error.future, isA<TimeoutException>());
      });

      test('a disk that never reads still times out', () async {
        final clock = Stopwatch()..start();
        await expectLater(
          download(_StalledDisk(), timeout: const Duration(milliseconds: 300)),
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
        await closed.future.timeout(const Duration(seconds: 5));
      });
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

/// [inner], whose writes fail with a full disk after [after] bytes.
final class _FailingDisk implements Disk {
  _FailingDisk(this.inner, this.after);

  final Disk inner;
  final int after;

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) {
    var count = 0;
    return inner.putStream(
      path,
      stream.map((chunk) {
        count += chunk.length;
        if (count > after) {
          throw const FileSystemException('No space left on device');
        }
        return chunk;
      }),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk that starts reading 500 ms late, and keeps the error it reads.
final class _LateDisk implements Disk {
  final Completer<Object> error = Completer<Object>();

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    try {
      await stream.drain<void>();
    } on Object catch (e) {
      error.complete(e);
      rethrow;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk that throws, rather than answers with an error, while it reads.
final class _ThrowingDisk implements Disk {
  @override
  Future<void> putStream(String path, Stream<List<int>> stream) {
    unawaited(stream.drain<void>().catchError((Object _) {}));
    throw const FileSystemException('denied');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file that Windows does not delete before the fifth try; one that
/// [isHidden] it does not even look for, and its disk is full.
final class _Held implements File {
  _Held(this._file, {this.isHidden = false});

  final File _file;
  final bool isHidden;
  int _tries = 0;

  @override
  String get path => _file.path;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final opened = await _file.open(mode: mode);
    return isHidden ? _Full(opened) : opened;
  }

  @override
  Future<bool> exists() async =>
      isHidden ? throw FileSystemException('denied', path) : _file.exists();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      ++_tries < 5
      ? throw PathAccessException(path, const OSError('in use', 32))
      : _file.delete();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An open file that takes nothing.
final class _Full implements RandomAccessFile {
  _Full(this._file);

  final RandomAccessFile _file;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async => throw const FileSystemException('disk full');
  @override
  Future<void> close() => _file.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk whose writes fail before they read their stream.
final class _RefusingDisk implements Disk {
  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    throw const FileSystemException('denied');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A disk that counts what it is given, 50 ms a chunk while [slow].
final class _SlowDisk implements Disk {
  bool slow = true;
  int written = 0;

  @override
  Future<void> putStream(String path, Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      if (slow) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      written += chunk.length;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
