import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/buffered_web_socket.dart';
import 'package:daravel/src/http/sse_body.dart';
import 'package:test/test.dart';

import 'support/raw_exchange.dart';

/// A client of `Response.sse` that is cut off for being slow holds nothing
/// any more: not what was queued for it, nor its connection.
void main() {
  group('what is queued for a client that is cut off', () {
    const limit = 10000;

    /// The chunks a client gets that stopped reading before [events] were
    /// sent, and reads on once it was cut off.
    Future<List<List<int>>> afterCut(
      Stream<Object?> events, {
      required Future<void> Function() send,
      required bool Function() isCut,
    }) async {
      final chunks = <List<int>>[];
      final client = sseStream(
        events,
        heartbeat: null,
        maxBufferedBytes: limit,
      ).listen(chunks.add);
      addTearDown(client.cancel);
      await pumpEventQueue();
      client.pause();
      chunks.clear();
      await send();
      final watch = Stopwatch()..start();
      while (!isCut() && watch.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(isCut(), isTrue, reason: 'it is slow');
      final ended = Completer<void>();
      client
        ..onDone(ended.complete)
        ..resume();
      await ended.future.timeout(const Duration(seconds: 5));
      return chunks;
    }

    test('is dropped, and it gets the reconnect delay alone', () async {
      final source = StreamController<Object?>();
      addTearDown(source.close);
      final chunks = await afterCut(
        source.stream,
        send: () async {
          for (var i = 0; i < 12; i++) {
            source.add('$i${'x' * 1000}');
          }
        },
        isCut: () => !source.hasListener,
      );
      expect(chunks.map(utf8.decode), ['retry: 1000\n\n']);
    });

    test('is dropped past four times the limit too', () async {
      final source = StreamController<Object?>(sync: true);
      addTearDown(source.close);
      final chunks = await afterCut(
        source.stream,
        send: () async {
          for (var i = 0; i < 1000 && source.hasListener; i++) {
            source.add('$i${'x' * 1000}');
          }
          expect(source.hasListener, isFalse, reason: 'cut at once');
        },
        isCut: () => !source.hasListener,
      );
      expect(chunks.map(utf8.decode), ['retry: 1000\n\n']);
    });

    test('is dropped for a subscriber of a state channel', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final chunks = await afterCut(
        channel.subscribe(),
        send: () async {
          for (var i = 0; i < 12; i++) {
            channel.publish([SseEvent('$i${'x' * 1000}', event: 'n$i')]);
          }
        },
        isCut: () => channel.subscribers == 0,
      );
      expect(chunks.map(utf8.decode), ['retry: 1000\n\n']);
    });

    test('an event that is being taken goes out whole, however large, and '
        'nothing behind it', () async {
      final source = StreamController<Object?>();
      addTearDown(source.close);
      final large = 'a' * 300000;
      final got = BytesBuilder();
      final ended = Completer<void>();
      late final StreamSubscription<List<int>>
      client; // ignore: cancel_subscriptions
      var isReading = true;
      client =
          sseStream(
            source.stream,
            heartbeat: null,
            maxBufferedBytes: limit,
          ).listen((chunk) {
            got.add(chunk);
            // The start of the large one was taken, no more.
            if (isReading && got.length > 100) {
              isReading = false;
              client.pause();
            }
          }, onDone: ended.complete);
      addTearDown(client.cancel);
      source
        ..add(large)
        ..add('b' * 20000);
      final watch = Stopwatch()..start();
      while (source.hasListener &&
          watch.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(source.hasListener, isFalse);
      client.resume();
      await ended.future.timeout(const Duration(seconds: 5));
      expect(
        utf8.decode(got.takeBytes()) ==
            ':\n\nevent: update\ndata: $large\n\nretry: 1000\n\n',
        isTrue,
      );
    });
  });

  test('errors of the source keep their place among its events', () async {
    final source = StreamController<Object?>();
    final seen = <String>[];
    final client = sseStream(source.stream, heartbeat: null).listen(
      (chunk) => seen.add(utf8.decode(chunk)),
      onError: (Object error) => seen.add('$error'),
    );
    addTearDown(client.cancel);
    await pumpEventQueue();
    client.pause();
    source
      ..add(1)
      ..addError('failed')
      ..add(2);
    await source.close();
    await pumpEventQueue();
    client.resume();
    await pumpEventQueue();
    expect(seen, [
      ':\n\n',
      'event: update\ndata: 1\n\n',
      'failed',
      'event: update\ndata: 2\n\n',
      'event: update\ndata: </stream>\n\n',
    ]);
  });

  group('over a real socket', () {
    late Application app;
    late ServerEngine engine;
    // ignore: close_sinks
    late StreamController<Object?> source;
    late SseBody body;

    /// What a test waits instead of [BufferedWebSocket.closeGraceCap], once it
    /// says so, and how often that was.
    Duration? grace;
    var graces = 0;
    final hurried = ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (grace case final shorter?
            when duration == BufferedWebSocket.closeGraceCap) {
          graces++;
          return parent.createTimer(zone, shorter, callback);
        }
        return parent.createTimer(zone, duration, callback);
      },
    );

    setUp(() async {
      grace = null;
      graces = 0;
      source = StreamController<Object?>();
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (r) => r.get('/slow', (_) {
              final response = Response.sse(
                source.stream,
                heartbeat: null,
                maxBufferedBytes: 64 * 1024,
              );
              body = (response.body as StreamBody).stream as SseBody;
              return response;
            }),
          )
          .create();
      await app.boot();
      engine = ServerEngine(
        app,
        const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await runZoned(engine.start, zoneSpecification: hurried);
    });

    tearDown(() async {
      await engine.stop(force: true);
      await app.shutdown();
    });

    /// Until the response has taken so many [chunks].
    Future<void> taken(int chunks) async {
      final watch = Stopwatch()..start();
      while (body.taken < chunks && watch.elapsed.inSeconds < 10) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(body.taken, greaterThanOrEqualTo(chunks));
    }

    /// A client that asked for the stream and reads nothing yet.
    Future<Socket> ask() async {
      final socket = await Socket.connect('127.0.0.1', engine.port!);
      addTearDown(socket.destroy);
      socket.done.ignore();
      shrinkReceiveBuffer(socket, 64 << 10);
      socket.write('GET /api/slow HTTP/1.1\r\nHost: localhost\r\n\r\n');
      while (!source.hasListener) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // The first write of a process may take long: it is done once the
      // event behind it is taken.
      source.add('hello');
      await taken(2);
      return socket;
    }

    /// Sends events until the client is cut off: how many.
    Future<int> flood() async {
      var sent = 0;
      while (source.hasListener && sent < 20000) {
        source.add('${sent++}:${'x' * 16384}');
        await Future<void>.delayed(Duration.zero);
      }
      expect(source.hasListener, isFalse, reason: 'it is slow');
      return sent;
    }

    /// Sends an event that is more than the systems of both ends hold, and
    /// one behind it, until the client is cut off: the first of them.
    Future<String> standStill() async {
      final large = 'a' * (10 << 20);
      source.add(large);
      await taken(3);
      source.add('b' * (100 << 10));
      final watch = Stopwatch()..start();
      while (source.hasListener && watch.elapsed.inSeconds < 10) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(source.hasListener, isFalse, reason: 'it is slow');
      return large;
    }

    Future<bool> answered(Duration within) async {
      final watch = Stopwatch()..start();
      while (engine.inFlight > 0 && watch.elapsed < within) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return engine.inFlight == 0;
    }

    test('a client that never reads loses its connection 30 seconds after it '
        'was cut off', () async {
      final socket = await ask(); // ignore: close_sinks
      grace = const Duration(seconds: 1);
      await standStill();
      expect(engine.inFlight, 1);
      // Not at once: it may come back to life.
      expect(await answered(const Duration(milliseconds: 700)), isFalse);
      expect(graces, greaterThan(0));
      expect(
        await answered(const Duration(seconds: 5)),
        isTrue,
        reason: 'its connection has ended',
      );
      // It finds out as soon as it reads.
      final rest = await socket
          .fold<int>(0, (sum, bytes) => sum + bytes.length)
          .then<Object>((sum) => sum, onError: (Object error) => error)
          .timeout(const Duration(seconds: 5));
      expect(rest, anyOf(isA<int>(), isA<SocketException>()));
      expect(app.container.make<SlowClients>().count(SlowClients.sse), 1);
    });

    test('a client that comes back to life in time gets whole events, then '
        'the reconnect delay, and none of what was queued', () async {
      final socket = await ask(); // ignore: close_sinks
      final sent = await flood();
      final got = BytesBuilder();
      final tail = _Tail();
      final ended = Completer<void>();
      socket.listen((bytes) {
        got.add(bytes);
        if (tail.isLast(bytes)) {
          ended.complete();
        }
      });
      await ended.future.timeout(const Duration(seconds: 10));
      final text = _unchunked(got.takeBytes());
      expect(text, endsWith('\n\nretry: 1000\n\n'));
      expect(text, isNot(contains('</stream>')));
      final events = RegExp(r'data: (\d+):x{16384}\n\n').allMatches(text);
      expect(
        [for (final event in events) int.parse(event[1]!)],
        [for (var i = 0; i < events.length; i++) i],
      );
      // 64 KiB waited at least.
      expect(events.length, lessThanOrEqualTo(sent - 4));
      expect(await answered(const Duration(seconds: 5)), isTrue);
    });

    test('a client that reads slowly but steadily is not cut in the middle '
        'of an event, however long that takes', () async {
      final socket = await ask(); // ignore: close_sinks
      if (Platform.isLinux) {
        // It tells which bytes arrived, so at this speed a second is enough.
        grace = const Duration(seconds: 1);
      }
      final large = await standStill();
      final watch = Stopwatch()..start();
      final got = BytesBuilder();
      final tail = _Tail();
      final ended = Completer<void>();
      late final StreamSubscription<Uint8List>
      reading; // ignore: cancel_subscriptions
      reading = socket.listen(
        (bytes) {
          got.add(bytes);
          if (tail.isLast(bytes)) {
            ended.complete();
            return;
          }
          // About 2 MiB a second: it takes several times the grace.
          reading.pause(
            Future<void>.delayed(
              Duration(microseconds: bytes.length * 1000000 ~/ (2 << 20)),
            ),
          );
        },
        onError: ended.completeError,
        onDone: () {
          if (!ended.isCompleted) {
            ended.completeError('cut after ${got.length} bytes');
          }
        },
      );
      await ended.future.timeout(const Duration(seconds: 40));
      expect(watch.elapsed, greaterThan(const Duration(seconds: 3)));
      final text = _unchunked(got.takeBytes());
      expect(
        text ==
            ':\n\nevent: update\ndata: hello\n\n'
                'event: update\ndata: $large\n\nretry: 1000\n\n',
        isTrue,
        reason: '${text.length} characters',
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}

/// Finds the last chunk of a response, however TCP splits it.
final class _Tail {
  String _last = '';

  bool isLast(Uint8List bytes) {
    final all = _last + latin1.decode(bytes);
    _last = all.substring(all.length > 5 ? all.length - 5 : 0);
    return _last == '0\r\n\r\n';
  }
}

/// The body of the chunked response [bytes].
String _unchunked(Uint8List bytes) {
  final all = latin1.decode(bytes);
  final body = StringBuffer();
  var at = all.indexOf('\r\n\r\n') + 4;
  while (true) {
    final end = all.indexOf('\r\n', at);
    final size = int.parse(all.substring(at, end), radix: 16);
    if (size == 0) {
      return '$body';
    }
    body.write(all.substring(end + 2, end + 2 + size));
    at = end + 2 + size + 2;
  }
}
