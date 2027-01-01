import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/file_response.dart';
import 'package:test/test.dart' hide addTearDown, printOnFailure;

import '../support/side_by_side.dart';
import '../support/temp_directory.dart';
import 'support/raw_exchange.dart';

/// `HTTP_SEND_TIMEOUT`: a client that takes nothing of its answer for that
/// long is disconnected, and nothing is held for it any more. One that reads
/// slowly is not, nor a stream that has nothing to send. Only Linux tells how
/// many bytes a client took: elsewhere nobody is disconnected.
void main() {
  sideBySide('a client that takes its answer slowly, or not', sending);

  test('the setting is read from the environment', () {
    Duration read(Map<String, String> env) =>
        ServeOptions.fromEnv(Env.fromMap(env)).sendTimeout;
    // More than the 2 MiB take that a Windows client confirms at once, at
    // 8 KiB/s: 256 s.
    expect(read(const {}), const Duration(seconds: 300));
    expect(const ServeOptions().sendTimeout, const Duration(seconds: 300));
    expect(
      read(const {'HTTP_SEND_TIMEOUT': '90'}),
      const Duration(seconds: 90),
    );
    expect(read(const {'HTTP_SEND_TIMEOUT': '0'}), Duration.zero);
    expect(
      () => read(const {'HTTP_SEND_TIMEOUT': '-1'}),
      throwsA(isA<EnvException>()),
    );
  });
}

void sending(Cases cases) {
  final Cases(:test, :alone, :group, :setUp, :tearDown) = cases;
  final onlyLinux = Platform.isLinux
      ? null
      : 'the system does not tell how many bytes a client took';

  const size = 16 << 20;
  const limit = Duration(seconds: 1);

  late Application app;
  late ServerEngine engine;
  late Directory folder;

  /// How many answers to a body nobody reads were made.
  var unread = 0;

  /// How often the source of a streamed answer was let go, and what it gave.
  var cancelled = 0;
  var given = 0;
  // ignore: close_sinks
  late StreamController<Object?> events;
  Future<void> Function(WebSocket socket)? onSocket;

  /// A source of [size] bytes that gives a chunk when it is asked for one.
  Stream<List<int>> chunks() {
    late final StreamController<List<int>> source;
    Timer? next;
    void give() {
      next?.cancel();
      next = Timer(Duration.zero, () {
        if (source.isPaused || !source.hasListener) {
          return;
        }
        if (given >= size) {
          source.close().ignore();
          return;
        }
        given += 32 << 10;
        source.add(Uint8List(32 << 10));
        give();
      });
    }

    source = StreamController<List<int>>(
      onListen: give,
      onResume: give,
      onCancel: () {
        next?.cancel();
        cancelled++;
      },
    );
    return source.stream;
  }

  Future<void> serve({
    Duration sendTimeout = limit,
    Duration idleTimeout = const Duration(seconds: 60),
    Duration shutdownTimeout = const Duration(seconds: 30),
    int? maxInFlight,
    Logger? logger,
    void Function()? onWriteFailure,
  }) async {
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        sendTimeout: sendTimeout,
        idleTimeout: idleTimeout,
        shutdownTimeout: shutdownTimeout,
        maxInFlight: maxInFlight,
      ),
      kernel: app.kernel,
      logger: logger ?? Logger(minimumLevel: LogLevel.critical),
      onWriteFailure: onWriteFailure,
    );
    await engine.start();
  }

  setUp(() async {
    cancelled = given = unread = 0;
    events = StreamController<Object?>();
    folder = await Directory.systemTemp.createTemp('send_timeout');
    final file = File('${folder.path}/large.bin');
    await file.writeAsBytes(Uint8List(size));
    app = Application.configure(basePath: folder.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r
              ..get(
                '/bytes',
                (_) => Response.bytes(Uint8List(size), contentType: 'a/b'),
              )
              ..post('/unread', (request) {
                unread++;
                return Response.bytes(
                  Uint8List(int.parse(request.query['size']!)),
                  contentType: 'a/b',
                );
              })
              ..post(
                '/stream',
                (_) => Response.stream(chunks(), contentType: 'a/b'),
              )
              ..get('/json', (_) => Response.json({'a': 'a' * size}))
              ..get('/text', (_) => Response.text('a' * size))
              ..get('/file', (_) => sendFile(file, inline: true))
              ..get('/download', (_) => sendFile(file, inline: false))
              ..get(
                '/stream',
                (_) => Response.stream(chunks(), contentType: 'a/b'),
              )
              ..get(
                '/rows',
                (_) => Response.streamJson(
                  chunks().map((chunk) => {'row': 'a' * chunk.length}),
                ),
              )
              ..get(
                '/events',
                (_) => Response.sse(
                  events.stream,
                  heartbeat: null,
                  maxBufferedBytes: 32 << 20,
                ),
              )
              ..get('/small', (_) => Response.json({'ok': true}));
          },
          web: (r) => r.ws('/ws', (socket, request) async {
            socket.listen((_) {});
            await onSocket?.call(socket);
          }),
        )
        .create();
    await app.boot();
  });

  tearDown(() async {
    await engine.stop(force: true);
    await app.shutdown();
    // A file that was being sent is closed a moment after its answer was given
    // up, and until then Windows keeps it. Nothing may hold it for longer.
    await deleteTempDirectory(folder, note: fail);
  });

  /// A client that asked for [path] and reads nothing yet.
  Future<Socket> ask(String path, {int buffer = 4096}) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.done.ignore();
    shrinkReceiveBuffer(socket, buffer);
    socket.write('GET $path HTTP/1.1\r\nHost: localhost\r\n\r\n');
    return socket;
  }

  /// A client that sends the start of a body nobody reads, and reads nothing.
  Future<Socket> upload({int bytes = size, String to = 'unread'}) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.done.ignore();
    shrinkReceiveBuffer(socket, 4096);
    socket.write(
      'POST /api/$to?size=$bytes HTTP/1.1\r\nHost: localhost\r\n'
      'Content-Length: 900000\r\n\r\nab',
    );
    return socket;
  }

  Future<bool> until(bool Function() isSo, Duration within) async {
    final watch = Stopwatch()..start();
    while (!isSo() && watch.elapsed < within) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return isSo();
  }

  const soon = Duration(seconds: 10);
  Future<void> underWay() async =>
      expect(await until(() => engine.inFlight == 1, soon), isTrue);

  group('a client that never reads is given up', skip: onlyLinux, () {
    for (final kind in [
      'bytes',
      'json',
      'text',
      'file',
      'download',
      'stream',
      'rows',
    ]) {
      test('of $kind', () async {
        await serve();
        final watch = Stopwatch()..start();
        await ask('/api/$kind');
        await underWay();
        expect(
          await until(() => engine.inFlight == 0, soon),
          isTrue,
          reason: 'still in flight after ${watch.elapsed}',
        );
        expect(watch.elapsed, greaterThan(limit), reason: 'not at once');
        expect(await until(() => engine.openConnections == 0, soon), isTrue);
        if (kind == 'stream' || kind == 'rows') {
          expect(await until(() => cancelled > 0, soon), isTrue);
          expect(cancelled, 1, reason: 'the source is let go, once');
          expect(given, lessThan(size));
        }
      });
    }

    test('of server-sent events whose source has ended', () async {
      await serve();
      await ask('/api/events');
      await underWay();
      events.add('a' * size);
      await events.close();
      expect(await until(() => engine.inFlight == 0, soon), isTrue);
      expect(await until(() => engine.openConnections == 0, soon), isTrue);
    });

    for (final (what, every) in const [
      ('whose source is quiet after that', null),
      ('that goes on in small pieces', Duration(milliseconds: 300)),
    ]) {
      test('of a stream of which the system has all, $what', () async {
        await serve();
        await ask('/api/events');
        await underWay();
        // More than the client has room for, and less than the system of the
        // server holds for it: nothing of it waits in Dart.
        events.add('a' * (200 << 10));
        final pieces = every == null
            ? null
            : Timer.periodic(every, (_) => events.add('b'));
        addTearDown(() => pieces?.cancel());
        expect(await until(() => engine.inFlight == 0, soon), isTrue);
        expect(events.hasListener, isFalse, reason: 'the source is let go');
        expect(engine.writeFailures, 1);
      });
    }

    test('and that is counted as a failed write, and logged', () async {
      final log = MemoryHandler();
      var failures = 0;
      await serve(
        logger: Logger(handlers: [log], minimumLevel: LogLevel.warning),
        onWriteFailure: () => failures++,
      );
      await ask('/api/bytes');
      await underWay();
      expect(await until(() => engine.inFlight == 0, soon), isTrue);
      expect(engine.writeFailures, 1);
      expect(failures, 1);
      expect(log.records, hasLength(1));
      expect(
        log.records.single.message,
        allOf(
          startsWith('Failed to write response for request '),
          contains('took nothing of its answer'),
        ),
      );
      // The next client that is served well adds none.
      expect((await exchange(engine.port!, 'GET /api/small')).status, 200);
      expect(engine.writeFailures, 1);
    });

    test('and its place is free for the next', () async {
      await serve(maxInFlight: 1);
      await ask('/api/bytes');
      await underWay();
      final refused = await exchange(engine.port!, 'GET /api/small');
      expect(refused.status, 503);
      expect(await until(() => engine.inFlight == 0, soon), isTrue);
      final next = await exchange(engine.port!, 'GET /api/small');
      expect(next.status, 200);
    });
  });

  // The server has such an answer to itself and sees each part of it leave, on
  // every system.
  for (final (what, sendTimeout, idleTimeout, setting) in const [
    ('the limit', limit, Duration(seconds: 60), 'HTTP_SEND_TIMEOUT'),
    (
      'the idle timeout where there is no limit',
      Duration.zero,
      Duration(seconds: 2),
      'HTTP_IDLE_TIMEOUT',
    ),
  ]) {
    test('a client that takes nothing of the answer to a body nobody reads is '
        'given up after $what, counted and logged', () async {
      final log = MemoryHandler();
      var failures = 0;
      await serve(
        sendTimeout: sendTimeout,
        idleTimeout: idleTimeout,
        logger: Logger(handlers: [log], minimumLevel: LogLevel.warning),
        onWriteFailure: () => failures++,
      );
      final watch = Stopwatch()..start();
      await upload();
      await underWay();
      expect(
        await until(() => engine.inFlight == 0, soon),
        isTrue,
        reason: 'still in flight after ${watch.elapsed}',
      );
      expect(watch.elapsed, greaterThan(limit), reason: 'not at once');
      expect(engine.writeFailures, 1);
      expect(failures, 1);
      expect(
        log.records.single.message,
        allOf(
          startsWith('Failed to write response for request '),
          contains('took nothing of its answer'),
          contains(setting),
        ),
      );
      expect(await until(() => engine.openConnections == 0, soon), isTrue);
    });
  }

  test('a streamed answer to a body nobody reads is written as any other: only '
      'Linux tells what the client took', () async {
    await serve();
    await upload(to: 'stream');
    await underWay();
    expect(
      await until(() => engine.inFlight == 0, limit * 6),
      Platform.isLinux,
    );
  });

  test('an answer that the system has whole is written, and the client is let '
      'go after the limit all the same', () async {
    const patient = Duration(seconds: 3);
    await serve(sendTimeout: patient);
    final watch = Stopwatch()..start();
    await upload(bytes: 100 << 10);
    expect(await until(() => unread == 1, soon), isTrue);
    expect(await until(() => engine.inFlight == 0, soon), isTrue);
    expect(engine.openConnections, 1, reason: 'over before it is let go');
    expect(await until(() => engine.openConnections == 0, soon), isTrue);
    expect(watch.elapsed, greaterThanOrEqualTo(patient), reason: 'not sooner');
    expect(engine.writeFailures, 0);
  }, skip: onlyLinux);

  test('a client that leaves in the middle of such an answer is no failed '
      'write', () async {
    await serve(sendTimeout: const Duration(minutes: 1));
    final socket = await upload();
    await underWay();
    socket.destroy();
    expect(await until(() => engine.inFlight == 0, soon), isTrue);
    expect(engine.writeFailures, 0);
  });

  test(
    'where the system does not tell what it took it is waited for',
    () async {
      await serve();
      await ask('/api/bytes');
      await underWay();
      await Future<void>.delayed(limit * 6);
      expect(engine.inFlight, 1);
    },
    skip: Platform.isLinux ? 'Linux tells' : null,
  );

  test('without a limit it is waited for', () async {
    await serve(sendTimeout: Duration.zero);
    await ask('/api/bytes');
    await underWay();
    await Future<void>.delayed(limit * 4);
    expect(engine.inFlight, 1);
  });

  group('a client is not cut that', () {
    // Alone: it has half the limit to read in time.
    alone('reads a little every half limit', () async {
      const patient = Duration(seconds: 2);
      await serve(sendTimeout: patient);
      // The system of a client confirms in steps, on Linux of 3 to 4 KiB with
      // the smallest buffer there is, once what came before it was that small
      // is read. On Windows Dart takes 64 KiB from it at once.
      final little = Platform.isLinux ? 4 << 10 : 64 << 10;
      const kinds = ['bytes', 'stream', 'file'];
      final got = {for (final kind in kinds) kind: 0};
      final clients = <RawSocket>[];
      final reading = <RawSocket>{};
      for (final kind in kinds) {
        final socket = await RawSocket.connect('127.0.0.1', engine.port!);
        addTearDown(socket.close);
        clients.add(socket);
        socket
          ..setRawOption(
            RawSocketOption.fromInt(
              RawSocketOption.levelSocket,
              Platform.isLinux ? 8 : 0x1002,
              2048,
            ),
          )
          ..readEventsEnabled = false;
        final events = socket.listen((event) {
          if (event == RawSocketEvent.read && reading.remove(socket)) {
            socket.readEventsEnabled = false;
            final most = got[kind] == 0 ? 1 << 20 : little;
            got[kind] = got[kind]! + (socket.read(most)?.length ?? 0);
          }
        });
        addTearDown(events.cancel);
        socket.write(
          'GET /api/$kind HTTP/1.1\r\nHost: localhost\r\n\r\n'.codeUnits,
        );
      }
      expect(await until(() => engine.inFlight == 3, soon), isTrue);
      for (var i = 0; i < 16; i++) {
        await Future<void>.delayed(patient ~/ 2);
        for (final socket in clients) {
          reading.add(socket);
          socket.readEventsEnabled = true;
        }
        expect(engine.inFlight, 3, reason: 'one was cut after $got');
      }
      expect(got.values, everyElement(greaterThan(8 * little)));
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('waits for events of a quiet source', () async {
      await serve();
      final socket = await ask('/api/events'); // ignore: close_sinks
      final got = BytesBuilder();
      socket.listen(got.add, onError: (Object _) {});
      await underWay();
      events.add('first');
      await Future<void>.delayed(limit * 5);
      expect(engine.inFlight, 1);
      events.add('second');
      expect(
        await until(
          () => String.fromCharCodes(got.toBytes()).contains('second'),
          soon,
        ),
        isTrue,
      );
    });

    test('reads nothing while a quiet source has nothing to send', () async {
      await serve();
      await ask('/api/events');
      await underWay();
      events.add('first');
      await Future<void>.delayed(limit * 5);
      expect(engine.inFlight, 1);
    });

    test('is a WebSocket, which has limits of its own', () async {
      onSocket = (socket) async {
        socket.add(Uint8List(3 << 20));
        await socket.done;
      };
      await serve();
      final socket = await ask('/ws');
      socket.destroy();
      final raw = await Socket.connect('127.0.0.1', engine.port!);
      addTearDown(raw.destroy);
      raw.done.ignore();
      shrinkReceiveBuffer(raw, 4096);
      raw.write(
        'GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n'
        'Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n',
      );
      expect(await until(() => engine.openWebSockets == 1, soon), isTrue);
      await Future<void>.delayed(limit * 4);
      expect(engine.openWebSockets, 1);
    });
  });

  test('a stop does not wait for the limit', () async {
    await serve(
      sendTimeout: const Duration(minutes: 1),
      shutdownTimeout: const Duration(seconds: 1),
    );
    for (final kind in ['bytes', 'file', 'stream', 'rows', 'events']) {
      await ask('/api/$kind');
    }
    expect(await until(() => engine.inFlight == 5, soon), isTrue);
    events.add('a' * size);
    await events.close();
    final watch = Stopwatch()..start();
    await engine.stop();
    expect(await until(() => engine.inFlight == 0, soon), isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });
}
