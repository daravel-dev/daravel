import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' show Service;
import 'dart:io';
import 'dart:io' as io show HttpException;
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/body_chunks.dart';
import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

import '../support/growth.dart';
import '../support/temp_directory.dart';
import 'support/vm_heap.dart';

/// In chunked transfer coding the client chooses the size of the chunks, and
/// `dart:io` hands each on by itself. A body sent byte by byte costs about
/// what any other of its size does: the small chunks are put together before
/// they are kept, handed on or written to the disk. What a reader sees of the
/// body stays as it was: the bytes and their order, the limit, pauses, errors.
void main() {
  const kib = 1024;

  /// [length] bytes, each in a chunk of its own.
  List<Uint8List> oneByOne(int length) => [
    for (var i = 0; i < length; i++) Uint8List(1)..[0] = i % 251,
  ];

  Uint8List joined(Iterable<List<int>> chunks) =>
      (BytesBuilder()..also(chunks)).takeBytes();

  group('a body kept whole', () {
    /// Reads [chunks] with `bytes()` and writes over them once all of them
    /// have come: how many bytes of the body were still those of a chunk.
    Future<int> heldOf(List<Uint8List> chunks) async {
      final incoming = _Incoming();
      final body = _requestOf(incoming).bytes();
      incoming.read(chunks);
      await pumpEventQueue();
      for (final chunk in chunks) {
        chunk.fillRange(0, chunk.length, 0xff);
      }
      incoming.end();
      return (await body).where((byte) => byte == 0xff).length;
    }

    test('keeps next to none of its one-byte chunks', () async {
      expect(await heldOf(oneByOne(20000)), lessThan(10));
    });

    test('keeps ordinary chunks as they are, without a copy', () async {
      for (final size in [64 * kib, 4 * kib, kib]) {
        // As many of them as one read of the socket has, each a view of it.
        List<Uint8List> read() {
          final bytes = Uint8List(64 * kib);
          return [
            for (var at = 0; at + size <= bytes.length; at += size + 7)
              Uint8List.sublistView(bytes, at, at + size),
          ];
        }

        final chunks = [for (var i = 0; i < 20; i++) ...read()];
        expect(await heldOf(chunks), chunks.length * size, reason: '$size');
      }
    });

    test('that came as one chunk is that chunk', () async {
      final incoming = _Incoming();
      final body = _requestOf(incoming).bytes();
      final chunk = Uint8List.fromList([1, 2, 3]);
      incoming
        ..read([chunk])
        ..end();
      expect(await body, same(chunk));
    });

    test('keeps no read of the socket for a small part of it', () async {
      // Chunks of 1 KiB, each with 63 KiB of chunk extensions before it: a
      // chunk is a view of all that was read with it.
      const parts = 400;
      final chunks = [
        for (var i = 0; i < parts; i++)
          Uint8List.sublistView(Uint8List(64 * kib), 63 * kib),
      ];
      final held = await heldOf(chunks) ~/ kib * (64 * kib);
      expect(held, lessThan(4 * parts * kib));
    });

    test('takes time in proportion to its length, byte by byte', () {
      return expectLinear(BodyChunks.most, (length) {
        final chunks = oneByOne(length);
        return () {
          final body = BodyChunks();
          chunks.forEach(body.add);
          return body.take().length;
        };
      });
    });

    test('has the bytes in their order, whatever the chunks', () async {
      for (var seed = 0; seed < 60; seed++) {
        final random = Random(seed);
        final chunks = _chunks(random);
        final incoming = _Incoming();
        final body = _requestOf(incoming).bytes();
        incoming.readAll(chunks, random);
        await pumpEventQueue();
        incoming.end();
        expect(await body, joined(chunks), reason: 'seed $seed');
      }
    });

    test('is refused with the chunk that goes over the limit', () async {
      final incoming = _Incoming();
      final request = _requestOf(incoming)..maxBodyBytes = 100;
      final body = request.bytes();
      final refused = expectLater(
        body,
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
      incoming.read(oneByOne(100));
      await pumpEventQueue();
      expect(request.bodyRefusedWhileReading, isFalse);
      incoming.read(oneByOne(1));
      expect(request.bodyRefusedWhileReading, isTrue);
      expect(request.bodyBytesRead, 101);
      await refused;
    });
  });

  group('a body as a stream', () {
    test('chunks that are here already come as one', () async {
      final incoming = _Incoming();
      final pieces = <List<int>>[];
      final done = _requestOf(incoming).bodyStream().forEach(pieces.add);
      final chunks = oneByOne(30000);
      for (var at = 0; at < chunks.length; at += 10000) {
        incoming.read(chunks.sublist(at, at + 10000));
        await pumpEventQueue();
      }
      incoming.end();
      await done;
      expect(joined(pieces), joined(chunks));
      expect(pieces.length, lessThan(10));
    });

    test('also for a reader that pauses at each piece', () async {
      final incoming = _Incoming();
      final pieces = <List<int>>[];
      final done = () async {
        await for (final piece in _requestOf(incoming).bodyStream()) {
          pieces.add(piece);
          await Future<void>.delayed(Duration.zero);
        }
      }();
      final chunks = oneByOne(200000);
      // What comes while the reader is busy waits in the parser, which hands
      // it on within the call that resumes it.
      for (var at = 0; at < chunks.length; at += 10000) {
        incoming.read(chunks.sublist(at, at + 10000));
      }
      incoming.end();
      await done;
      expect(joined(pieces), joined(chunks));
      expect(pieces.length, lessThan(20));
      expect(pieces.map((piece) => piece.length).reduce(max), 64 * kib);
    });

    test('ordinary chunks are handed on as they are', () async {
      final incoming = _Incoming();
      final chunks = [
        for (final size in [64 * kib, 1024, 3000, 64 * kib]) Uint8List(size),
      ];
      final pieces = _requestOf(incoming).bodyStream().toList();
      incoming
        ..read(chunks)
        ..end();
      final got = await pieces;
      expect(got, hasLength(chunks.length));
      for (var i = 0; i < chunks.length; i++) {
        expect(got[i], same(chunks[i]));
      }
    });

    test('a small chunk is handed on in the turn it came in', () async {
      final incoming = _Incoming();
      final pieces = <List<int>>[];
      final done = _requestOf(incoming).bodyStream().forEach(pieces.add);
      await pumpEventQueue();
      for (var i = 1; i <= 5; i++) {
        incoming.read(oneByOne(3));
        final turn = Completer<int>();
        Timer.run(() => turn.complete(pieces.length));
        expect(await turn.future, i, reason: 'chunks $i');
      }
      incoming.end();
      await done;
    });

    test('what came before the limit comes before the refusal', () async {
      final incoming = _Incoming();
      final request = _requestOf(incoming)..maxBodyBytes = 100;
      final events = _eventsOf(request.bodyStream());
      final chunks = oneByOne(150);
      await pumpEventQueue();
      incoming.read(chunks);
      expect(request.bodyBytesRead, 101);
      expect(request.bodyRefusedWhileReading, isTrue);
      expect(await events, [
        joined(chunks.take(100)),
        isA<PayloadTooLargeHttpException>(),
      ]);
    });

    test('a read that is aborted has what came before', () async {
      final incoming = _Incoming();
      final request = _requestOf(incoming);
      final events = _eventsOf(request.bodyStream());
      final chunks = oneByOne(50);
      await pumpEventQueue();
      incoming.read(chunks);
      request.abortBodyRead(StateError('too slow'));
      // Nobody hears of these any more.
      incoming.read(oneByOne(50));
      await pumpEventQueue();
      expect(await events, [joined(chunks), isA<StateError>()]);
      expect(request.bodyRefusedWhileReading, isTrue);
    });

    test('a reader may give up or leave at the first piece', () async {
      const broken = io.HttpException('Connection closed');
      for (final (chunks, end) in [
        // What makes the small chunks before it a piece: a larger one, one
        // too many, an error.
        ([...oneByOne(3), Uint8List(5000)], null),
        (oneByOne(64 * kib + 1), null),
        (oneByOne(3), broken),
      ]) {
        for (final leaves in [false, true]) {
          final reason = '${chunks.length} chunks, leaves: $leaves';
          final uncaught = <Object>[];
          final bytes = <int>[];
          final errors = <Object>[];
          await runZonedGuarded(() async {
            final incoming = _Incoming();
            final request = _requestOf(incoming);
            late final StreamSubscription<List<int>> reading;
            reading = request.bodyStream().listen((piece) {
              bytes.addAll(piece);
              if (leaves) {
                unawaited(reading.cancel());
              } else {
                request.abortBodyRead(StateError('enough'));
              }
            }, onError: errors.add);
            await pumpEventQueue();
            incoming
              ..read(chunks)
              ..end(end);
            await pumpEventQueue();
          }, (error, _) => uncaught.add(error));
          expect(uncaught, isEmpty, reason: reason);
          expect(errors, [if (!leaves) isA<StateError>()], reason: reason);
          expect(bytes, isNotEmpty, reason: reason);
          expect(
            bytes,
            joined(chunks).sublist(0, bytes.length),
            reason: reason,
          );
        }
      }
    });

    test('an error of the connection comes after the bytes', () async {
      final incoming = _Incoming();
      final events = _eventsOf(_requestOf(incoming).bodyStream());
      final chunks = oneByOne(50);
      await pumpEventQueue();
      incoming
        ..read(chunks)
        ..end(const io.HttpException('Connection closed while receiving data'));
      expect(await events, [
        joined(chunks),
        isA<ClientDisconnectedException>(),
      ]);
    });

    test('a reader that pauses gets the rest once it resumes', () async {
      final incoming = _Incoming();
      final bytes = <int>[];
      var isDone = false;
      final reading = _requestOf(incoming)
          .bodyStream()
          .listen(bytes.addAll, onDone: () => isDone = true);
      addTearDown(reading.cancel);
      final chunks = oneByOne(500);
      await pumpEventQueue();
      incoming.read(chunks.sublist(0, 200));
      reading.pause();
      final before = bytes.length;
      incoming.read(chunks.sublist(200));
      await pumpEventQueue();
      expect(bytes, hasLength(before));
      reading.resume();
      await pumpEventQueue();
      expect(bytes, joined(chunks));
      incoming.end();
      await pumpEventQueue();
      expect(isDone, isTrue);
    });

    test('a reader that leaves hears nothing more', () async {
      final errors = <Object>[];
      int? heard;
      final isCancelled = <bool>[];
      await runZonedGuarded(() async {
        final incoming = _Incoming();
        final bytes = <int>[];
        final request = _requestOf(incoming);
        final reading = request.bodyStream().listen(bytes.addAll);
        await pumpEventQueue();
        incoming.read(oneByOne(50));
        final before = bytes.length;
        unawaited(reading.cancel());
        await pumpEventQueue();
        heard = bytes.length - before;
        // Not before the answer: it would end the connection.
        isCancelled.add(incoming.isCancelled);
        expect(request.bodyRefusedWhileReading, isTrue);
        await request.releaseRefusedBody();
        isCancelled.add(incoming.isCancelled);
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
      expect(heard, 0);
      expect(isCancelled, [false, true]);
    });

    test('has the bytes in their order, whatever the chunks and the '
        'pauses', () async {
      for (var seed = 0; seed < 60; seed++) {
        final random = Random(seed);
        final chunks = _chunks(random);
        final incoming = _Incoming();
        final bytes = BytesBuilder();
        final done = Completer<void>();
        late final StreamSubscription<List<int>> reading;
        reading = _requestOf(incoming).bodyStream().listen((piece) {
          bytes.add(piece);
          switch (random.nextInt(4)) {
            case 0:
              reading.pause(Future<void>.delayed(Duration.zero));
            case 1:
              reading.pause(Future<void>.value());
          }
        }, onDone: done.complete);
        addTearDown(reading.cancel);
        incoming
          ..readAll(chunks, random)
          ..end();
        await done.future;
        expect(bytes.takeBytes(), joined(chunks), reason: 'seed $seed');
      }
    });
  });

  group('an upload', () {
    late Directory directory;
    late _Disk disk;

    setUp(() {
      directory = Directory.systemTemp.createTempSync('daravel_chunks_');
      addTearDown(() => deleteTempDirectory(directory));
      disk = _Disk();
    });

    Future<MultipartBody> parse(Stream<List<int>> body) =>
        IOOverrides.runWithIOOverrides(
          () => parseMultipart(body, 'X', tempDirectory: directory),
          disk,
        );

    final head = latin1.encode(
      '--X\r\ncontent-disposition: form-data; name="f"; filename="a.bin"\r\n'
      '\r\n',
    );
    final tail = latin1.encode('\r\n--X--\r\n');

    test('in one-byte chunks is a few writes', () async {
      final content = joined(oneByOne(100 * kib));
      final body = await parse(
        Stream.fromIterable([
          head,
          for (final byte in content) [byte],
          tail,
        ]),
      );
      expect(body.files.single.readAsBytesSync(), content);
      expect(body.files.single.size, content.length);
      expect(disk.writes, lessThan(10));
    });

    test('of small and large pieces in turn is not many more', () async {
      final random = Random(1);
      final pieces = [
        head,
        for (var i = 0; i < 400; i++) ...[
          [random.nextInt(256)],
          Uint8List(1 + random.nextInt(20 * kib))..[0] = 7,
        ],
        tail,
      ];
      final size =
          pieces.fold(0, (size, piece) => size + piece.length) -
          head.length -
          tail.length;
      final body = await parse(Stream.fromIterable(pieces));
      expect(
        body.files.single.readAsBytesSync(),
        joined(pieces.sublist(1, pieces.length - 1)),
      );
      expect(disk.writes, lessThan(size / (16 * kib) + 2));
    });

    test('full of what may begin its boundary is not cut up', () async {
      // The parser goes back at each of them.
      for (final almost in ['\r\n--', '\r', '\r\n-', '\r\n--Y', '\r\n\r\n--']) {
        disk.writes = 0;
        final content = latin1.encode(almost * (300 * kib ~/ almost.length));
        final body = await parse(
          Stream.fromIterable([
            head,
            for (var at = 0; at < content.length; at += 64 * kib)
              content.sublist(at, min(at + 64 * kib, content.length)),
            tail,
          ]),
        );
        expect(body.files.single.readAsBytesSync(), content);
        expect(disk.writes, lessThan(20), reason: jsonEncode(almost));
      }
    });

    test('that breaks off leaves few writes behind', () async {
      // A disk that stands still, until the body has broken off.
      final works = Completer<void>();
      disk.stalls = works.future;
      Stream<List<int>> body() async* {
        yield head;
        yield* Stream.fromIterable(oneByOne(100 * kib));
        Timer(const Duration(milliseconds: 50), works.complete);
        throw const PayloadTooLargeHttpException();
      }

      await expectLater(
        parse(body()),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
      expect(disk.writes, lessThan(10));
      expect(directory.listSync(), isEmpty);
    });
  });

  group('memory', () {
    late VmHeap heap;

    setUp(() async {
      var service = await Service.getInfo();
      if (service.serverUri == null) {
        service = await Service.controlWebServer(
          enable: true,
          silenceOutput: true,
        );
        addTearDown(Service.controlWebServer);
      }
      heap = await VmHeap.connect(
        '${service.serverUri}',
        isolate: Service.getIsolateId(Isolate.current),
      );
      addTearDown(heap.close);
    });

    const size = 500000;

    /// The bytes held for each byte of a body of [size] bytes between [head]
    /// and [tail], which came in reads of the socket like those of [next],
    /// once all but [tail] has come.
    Future<double> heldFor(
      Future<Object?> Function(Request request) read,
      List<Uint8List> Function() next, {
      String type = 'application/octet-stream',
      String head = '',
      String tail = '',
    }) async {
      final incoming = _Incoming(type);
      final request = _requestOf(incoming);
      final before = await heap.liveBytes();
      final reading = read(request);
      incoming.read([latin1.encode(head)]);
      await pumpEventQueue();
      // By itself, so that nothing here holds the last chunks.
      int send() {
        final chunks = next();
        incoming.read(chunks);
        return chunks.fold(0, (sum, chunk) => sum + chunk.length);
      }

      for (var sent = 0; sent < size;) {
        sent += send();
        await pumpEventQueue();
      }
      final after = await heap.liveBytes();
      incoming
        ..read([latin1.encode(tail)])
        ..end();
      await reading;
      return (after - before) / size;
    }

    /// One read of the socket: chunks of [sizes] in turn, with [between] bytes
    /// of something else before each.
    List<Uint8List> oneRead(List<int> sizes, {int between = 0}) {
      final bytes = Uint8List(64 * kib);
      final chunks = <Uint8List>[];
      var at = between;
      for (var i = 0; at + sizes[i % sizes.length] <= bytes.length; i++) {
        final end = at + sizes[i % sizes.length];
        chunks.add(Uint8List.sublistView(bytes, at, end));
        at = end + between;
      }
      return chunks;
    }

    test('a body takes a few times its size, whatever the chunks', () async {
      Future<Object?> bytes(Request request) => request.bytes();
      Future<Object?> all(Request request) => request.all();
      List<Uint8List> single() => oneRead([1], between: 5);
      Future<double> asField() => heldFor(
        all,
        single,
        type: 'multipart/form-data; boundary=X',
        head: '--X\r\ncontent-disposition: form-data; name="f"\r\n\r\n',
        tail: '\r\n--X--\r\n',
      );
      // Once before, for what the code itself takes.
      await heldFor(bytes, single);
      await asField();
      final held = {
        'one byte each': await heldFor(bytes, single),
        'one byte each, a field': await asField(),
        'two of one byte, then 1 KiB': await heldFor(
          bytes,
          () => oneRead([1, 1, kib], between: 5),
        ),
        '1 KiB behind 60 KiB of extensions': await heldFor(
          bytes,
          () => oneRead([kib], between: 60 * kib),
        ),
      };
      expect(held, {for (final name in held.keys) name: lessThan(4)});
    });
  });

  group('on a socket', () {
    late ServerEngine engine;
    late _Disk disk;

    /// The input that a route read last.
    Object? seen;

    setUp(() async {
      disk = _Disk();
      seen = null;
      IOOverrides.global = disk;
      addTearDown(() => IOOverrides.global = null);
      Future<Object?> echo(Request request) async {
        final input = await request.all();
        return seen = {
          for (final MapEntry(:key, :value) in input.entries)
            key: value is UploadedFile
                ? [value.clientName, base64Encode(await value.bytes())]
                : value,
        };
      }

      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router
                ..post('/echo', echo)
                ..post('/pieces', (request) async {
                  var pieces = 0, length = 0;
                  await for (final piece in request.bodyStream()) {
                    pieces++;
                    length += piece.length;
                  }
                  return {'pieces': pieces, 'length': length};
                })
                ..post('/slow', echo).timeout(const Duration(milliseconds: 300))
                ..post('/small', echo).bodyLimit(1000);
              // A form sent to it is read by the method override, which gives
              // the read up at the timeout.
              router
                  .put('/form', echo)
                  .timeout(const Duration(milliseconds: 300));
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      engine = ServerEngine(
        app,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
      addTearDown(engine.stop);
    });

    /// What the server answers to [body], sent in chunks of one byte, or with
    /// its length when not [inChunks]; without its end when it [stops].
    Future<String> send(
      String path,
      String type,
      List<int> body, {
      bool inChunks = true,
      bool stops = false,
    }) async {
      final socket = await Socket.connect('127.0.0.1', engine.port!);
      addTearDown(socket.destroy);
      final answer = latin1.decoder.bind(socket).join();
      final out = BytesBuilder()
        ..add(
          latin1.encode(
            'POST $path HTTP/1.1\r\nHost: localhost\r\nContent-Type: $type\r\n'
            'Accept: application/json\r\nConnection: close\r\n'
            '${inChunks ? 'Transfer-Encoding: chunked' : 'Content-Length: ${body.length}'}'
            '\r\n\r\n',
          ),
        );
      if (inChunks) {
        for (final byte in body) {
          out.add([0x31, 13, 10, byte, 13, 10]);
        }
        if (!stops) {
          out.add(latin1.encode('0\r\n\r\n'));
        }
      } else {
        out.add(body);
      }
      socket.add(out.takeBytes());
      try {
        await socket.flush();
      } on SocketException {
        // Answered and closed before all of it was sent.
      }
      final text = await answer
          .onError<SocketException>((_, _) => '')
          .timeout(const Duration(seconds: 60));
      socket.destroy();
      return text;
    }

    Future<void> isFree() async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (engine.inFlight != 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.inFlight, 0);
      seen = null;
      expect(
        await send('/echo', 'application/json', utf8.encode('{"a":1}')),
        startsWith('HTTP/1.1 200'),
      );
      expect(seen, {'a': 1});
    }

    const upload = 'multipart/form-data; boundary=X';
    final content = joined(oneByOne(30 * kib));
    final form = joined([
      latin1.encode('--X\r\ncontent-disposition: form-data; name="t"\r\n\r\n'),
      utf8.encode('Größe'),
      latin1.encode(
        '\r\n--X\r\ncontent-disposition: form-data; name="f"; '
        'filename="a.bin"\r\n\r\n',
      ),
      content,
      latin1.encode('\r\n--X--\r\n'),
    ]);

    test('JSON, a form and an upload in one-byte chunks are read as any '
        'other', () async {
      for (final (type, body) in [
        (
          'application/json',
          utf8.encode(
            jsonEncode({
              'name': 'Größe',
              'list': [for (var i = 0; i < 3000; i++) i],
            }),
          ),
        ),
        (
          'application/x-www-form-urlencoded',
          utf8.encode('name=Gr%C3%B6%C3%9Fe&text=${'a+b' * 3000}'),
        ),
        (upload, form),
      ]) {
        final whole = await send('/echo', type, body, inChunks: false);
        expect(whole, startsWith('HTTP/1.1 200'), reason: type);
        final expected = seen;
        seen = null;
        final answer = await send('/echo', type, body);
        expect(answer, startsWith('HTTP/1.1 200'), reason: type);
        expect(seen, expected, reason: type);
        expect(expected, isNotEmpty, reason: type);
      }
    });

    test('an upload in one-byte chunks is a few writes', () async {
      expect(await send('/echo', upload, form), startsWith('HTTP/1.1 200'));
      expect((seen! as Map<String, Object?>)['f'], [
        'a.bin',
        base64Encode(content),
      ]);
      expect(disk.writes, lessThan(10));
    });

    test('a stream of one-byte chunks comes in few pieces', () async {
      final answer = await send('/pieces', 'application/octet-stream', content);
      final said = jsonDecode(
        answer.substring(answer.indexOf('\r\n\r\n') + 4),
      ) as Map<String, Object?>;
      expect(said['length'], content.length);
      // One for each read of the socket, or somewhat more.
      expect(said['pieces'], lessThan(content.length ~/ 50));
    });

    test('a body in one-byte chunks over the limit is a 413', () async {
      for (final (type, body) in [
        ('application/json', content),
        ('application/x-www-form-urlencoded', content),
        (upload, form),
      ]) {
        final answer = await send('/small', type, body);
        expect(answer, startsWith('HTTP/1.1 413'), reason: type);
        expect(
          answer.toLowerCase(),
          contains('connection: close'),
          reason: type,
        );
        expect(seen, isNull);
      }
      expect(disk.writes, lessThan(10));
      await isFree();
    });

    test('a body in one-byte chunks that stops half way ends at the '
        'timeout', () async {
      for (final (path, type, body) in [
        ('/slow', 'application/json', content),
        ('/slow', upload, form.sublist(0, form.length ~/ 2)),
        ('/form', 'application/x-www-form-urlencoded', content),
        ('/form', upload, form.sublist(0, form.length ~/ 2)),
      ]) {
        disk.writes = 0;
        final answer = await send(path, type, body, stops: true);
        expect(answer, startsWith('HTTP/1.1 503'), reason: '$path $type');
        expect(seen, isNull, reason: '$path $type');
        expect(disk.writes, lessThan(10), reason: '$path $type');
      }
      await isFree();
    });
  });
}

/// Chunks as a client may choose them, small and large ones mixed.
List<Uint8List> _chunks(Random random) {
  const sizes = [1, 1, 1, 2, 7, 100, 1000, 1023, 1024, 1025, 5000, 65536];
  return [
    for (var i = random.nextInt(3000); i >= 0; i--)
      Uint8List.fromList([
        for (var n = _size(random, sizes); n > 0; n--) random.nextInt(256),
      ]),
  ];
}

/// Mostly one of the first, seldom one of the last.
int _size(Random random, List<int> sizes) =>
    sizes[random.nextInt(random.nextInt(random.nextInt(sizes.length) + 1) + 1)];

/// What comes of [stream] in its order: errors, and the bytes between them as
/// one list.
Future<List<Object>> _eventsOf(Stream<List<int>> stream) {
  final events = <Object>[];
  final done = Completer<List<Object>>();
  stream.listen(
    (piece) {
      if (events.lastOrNull case final List<int> bytes) {
        bytes.addAll(piece);
      } else {
        events.add([...piece]);
      }
    },
    onError: events.add,
    onDone: () => done.complete(events),
  );
  return done.future;
}

Request _requestOf(_Incoming incoming) =>
    Request.fromHttpRequest(incoming, id: 'small-chunks');

/// A request whose body comes as the parser of `dart:io` hands it on: every
/// chunk of one read of the socket in one call, until the listener pauses.
/// What is left of the read comes within the call that resumes it, and a
/// stream then hands on each in a microtask of its own.
final class _Incoming extends Stream<Uint8List> implements HttpRequest {
  _Incoming([String type = 'application/octet-stream'])
    : headers = _Headers(type);

  final ListQueue<Uint8List> _left = ListQueue<Uint8List>();
  bool _isPaused = true;
  bool _isParsing = false;
  bool _isEnding = false;
  Object? _error;

  bool isCancelled = false;

  late final StreamController<Uint8List> _body = StreamController<Uint8List>(
    sync: true,
    onListen: _resume,
    onPause: () => _isPaused = true,
    onResume: _resume,
    onCancel: () {
      isCancelled = true;
      _left.clear();
    },
  );

  /// One read of the socket that has [chunks] of the body.
  void read(Iterable<Uint8List> chunks) {
    _left.addAll(chunks);
    _parse();
  }

  /// [chunks] in reads of any size.
  void readAll(List<Uint8List> chunks, Random random) {
    for (var at = 0; at < chunks.length;) {
      final end = min(chunks.length, at + 1 + random.nextInt(500));
      read(chunks.sublist(at, end));
      at = end;
    }
  }

  /// The body ends, or fails with [error].
  void end([Object? error]) {
    _isEnding = true;
    _error = error;
    _parse();
  }

  void _resume() {
    _isPaused = false;
    _parse();
  }

  void _parse() {
    if (_isParsing) {
      return;
    }
    _isParsing = true;
    while (!_isPaused && _left.isNotEmpty) {
      _body.add(_left.removeFirst());
    }
    _isParsing = false;
    if (_isEnding && !_isPaused && !_body.isClosed) {
      if (_error case final error?) {
        _body.addError(error);
      }
      _body.close();
    }
  }

  @override
  final HttpHeaders headers;
  @override
  String get method => 'POST';
  @override
  String get protocolVersion => '1.1';
  @override
  Uri get uri => Uri(path: '/');
  @override
  HttpConnectionInfo? get connectionInfo => null;
  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _body.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Headers implements HttpHeaders {
  _Headers(String type)
    : _values = {
        'host': ['localhost'],
        'content-type': [type],
        'transfer-encoding': ['chunked'],
      };

  final Map<String, List<String>> _values;
  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];
  @override
  void forEach(void Function(String, List<String>) action) =>
      _values.forEach(action);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The disk, which counts the writes to the files of uploads.
final class _Disk extends IOOverrides {
  int writes = 0;

  /// What every write waits for.
  Future<void>? stalls;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.contains('upload-') ? _Upload(file, this) : file;
  }
}

final class _Upload implements File {
  _Upload(this._file, this._disk);

  final File _file;
  final _Disk _disk;

  @override
  String get path => _file.path;
  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) => IOSink(_Writes(_file.openWrite(mode: mode), _disk));
  @override
  Uint8List readAsBytesSync() => _file.readAsBytesSync();
  @override
  Future<Uint8List> readAsBytes() => _file.readAsBytes();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Writes implements StreamConsumer<List<int>> {
  _Writes(this._file, this._disk);

  // Closed by [close].
  // ignore: close_sinks
  final IOSink _file;
  final _Disk _disk;

  @override
  Future<void> addStream(Stream<List<int>> stream) => _file.addStream(
    stream.asyncMap((bytes) async {
      if (_disk.stalls case final stalls?) {
        await stalls;
      }
      _disk.writes++;
      return bytes;
    }),
  );

  @override
  Future<void> close() => _file.close();
}

extension on BytesBuilder {
  void also(Iterable<List<int>> chunks) => chunks.forEach(add);
}
