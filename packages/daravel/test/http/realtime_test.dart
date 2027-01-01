import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/buffered_web_socket.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/websocket_counts.dart';

/// Lets a request through only with `x-allowed`, and leaves a value for the
/// handler (it runs in the same request scope).
final class _Gate implements Middleware {
  const _Gate();
  @override
  Future<Response> handle(Request request, Next next) {
    final who = request.header('x-allowed');
    if (who == null) {
      return Future.value(
        Response.json(const {'message': 'Unauthenticated.'}, status: 401),
      );
    }
    request.attributes['who'] = who;
    return next(request);
  }
}

/// Reads until [needle] has arrived (TCP may split or join chunks).
Future<String> readUntil(StreamIterator<String> chunks, String needle) async {
  final seen = StringBuffer();
  while (!seen.toString().contains(needle)) {
    if (!await chunks.moveNext()) {
      fail('stream ended before "$needle"; got "$seen"');
    }
    seen.write(chunks.current);
  }
  return seen.toString();
}

Future<String> readToEnd(StreamIterator<String> chunks) async {
  final rest = StringBuffer();
  while (await chunks.moveNext()) {
    rest.write(chunks.current);
  }
  return rest.toString();
}

void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  group('SseEvent', () {
    test('generated event names cannot inject lines', () {
      for (var seed = 0; seed < 500; seed++) {
        final random = Random(seed);
        final name = List.generate(
          64,
          (_) => ['a', ':', '\r', '\n'][random.nextInt(4)],
        ).join();
        final expected = name.replaceAll('\r', '').replaceAll('\n', '');
        expect(
          SseEvent('hello', event: name).encode(),
          'event: $expected\ndata: hello\n\n',
          reason: 'seed $seed',
        );
      }
    });

    test('CI reports event name filtering costs', () {
      final cases = <String, String>{
        'long-name': 'a' * (1024 * 1024),
        'many-breaks': '\r\n' * (512 * 1024),
        'mixed': List.generate(65536, (i) => 'item$i\n').join(),
      };
      for (final entry in cases.entries) {
        final event = SseEvent('x', event: entry.value);
        final timer = Stopwatch()..start();
        for (var i = 0; i < 20; i++) {
          event.encode();
        }
        timer.stop();
        print(
          'sse ${entry.key}: ${entry.value.length} characters, 20 runs, ${timer.elapsedMicroseconds} us',
        );
      }
    }, skip: Platform.environment['CI'] != 'true' ? 'CI timing only' : false);
    test('event and id cannot add fields or frames', () {
      expect(
        const SseEvent(
          'hello',
          event: 'msg\r\n\ndata: injected',
          id: '1\r\n\nevil',
        ).encode(),
        'event: msgdata: injected\nid: 1evil\ndata: hello\n\n',
      );
      expect(
        const SseEvent.comment('one\r\ntwo\rthree').encode(),
        ': one\n: two\n: three\n\n',
      );
    });
    test('frames follow the EventSource format', () {
      expect(const SseEvent('hi').encode(), 'event: update\ndata: hi\n\n');
      expect(
        const SseEvent(
          {'a': 1},
          event: 'tick',
          id: '7',
          retry: Duration(seconds: 3),
        ).encode(),
        'event: tick\nid: 7\nretry: 3000\ndata: {"a":1}\n\n',
      );
      expect(
        const SseEvent('one\ntwo').encode(),
        'event: update\ndata: one\ndata: two\n\n',
      );
      expect(const SseEvent(42).encode(), 'event: update\ndata: 42\n\n');
      expect(const SseEvent.comment('keep-alive').encode(), ': keep-alive\n\n');
      expect(const SseEvent.comment('').encode(), ':\n\n');
    });
  });

  group('over a real socket', () {
    late Application app;
    late ServerEngine engine;
    late StreamController<Object?> source;
    late Completer<void> cancelled;
    WebSocket? flooded;

    setUp(() async {
      source = StreamController<Object?>();
      cancelled = Completer<void>();
      source.onCancel = () {
        if (!cancelled.isCompleted) {
          cancelled.complete();
        }
      };
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (r) {
              r.get('/events', (_) => Response.sse(source.stream));
              r.get(
                '/watched',
                (_) => Response.sse(
                  source.stream,
                  heartbeat: const Duration(milliseconds: 50),
                ),
              );
              r.get(
                '/quiet',
                (_) => Response.sse(
                  StreamController<Object?>().stream,
                  heartbeat: const Duration(milliseconds: 50),
                  endStreamWith: null,
                ),
              );
              r.get(
                '/slow',
                (_) => Response.sse(
                  source.stream,
                  heartbeat: null,
                  maxBufferedBytes: 64 * 1024,
                ),
              );
              r.get(
                '/burst',
                (_) => Response.sse(Stream<Object?>.fromIterable([1, 2])),
              );
              r.ws(
                '/flood',
                (socket, request) => flooded = socket,
                // Uncompressed: a frame of one repeated letter would deflate to
                // almost nothing and never fill the socket.
                compress: false,
                maxBufferedBytes: 64 * 1024,
              );
              r.ws('/rooms/{room}', (socket, request) {
                socket.add('joined ${request.param<String>('room')}');
                socket.listen((message) => socket.add('echo: $message'));
              });
              r.ws('/tiny', (socket, request) {
                socket.listen(
                  (message) => socket.add('got ${'$message'.length}'),
                );
              }, maxPayloadBytes: 16);
              r
                  .ws('/private', (socket, request) {
                    socket.add('hello ${request.attributes['who']}');
                  })
                  .middleware(const [_Gate()]);
            },
          )
          .create();
      await app.boot();
      engine = ServerEngine(
        app,
        const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          shutdownTimeout: Duration(seconds: 10),
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
    });

    tearDown(() async {
      flooded = null;
      await engine.stop();
      await app.shutdown();
    });

    Uri http(String path) => Uri.parse('http://127.0.0.1:${engine.port}$path');
    String ws(String path) => 'ws://127.0.0.1:${engine.port}$path';

    Future<(HttpClientResponse, StreamIterator<String>)> open(
      HttpClient client,
      String path,
    ) async {
      final request = await client.getUrl(http(path));
      final response = await request.close();
      return (response, StreamIterator(response.transform(utf8.decoder)));
    }

    test('events arrive as they are sent, then the end event', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final (response, chunks) = await open(client, '/api/events');
      expect(response.statusCode, 200);
      expect(response.headers.contentType?.mimeType, 'text/event-stream');
      expect(response.headers.value('cache-control'), 'no-cache');
      expect(response.headers.value('x-accel-buffering'), 'no');

      // The headers came at once (an empty comment opens the stream), and
      // nothing is buffered: each event shows up while the stream is open.
      expect(await readUntil(chunks, ':\n\n'), ':\n\n');
      source.add({'n': 1});
      expect(
        await readUntil(chunks, '{"n":1}\n\n'),
        'event: update\ndata: {"n":1}\n\n',
      );
      source.add(const SseEvent('done soon', event: 'status'));
      expect(
        await readUntil(chunks, 'done soon\n\n'),
        'event: status\ndata: done soon\n\n',
      );
      await source.close();
      expect(await readToEnd(chunks), 'event: update\ndata: </stream>\n\n');
    });

    test(
      'a client that goes away cancels the source at the next heartbeat',
      () async {
        final client = HttpClient();
        final (_, chunks) = await open(client, '/api/watched');
        source.add('first');
        await readUntil(chunks, 'data: first');
        client.close(force: true);
        await cancelled.future.timeout(const Duration(seconds: 5));
      },
    );

    // A timer counts whole milliseconds, so 500 µs are 0 to it.
    for (final none in const [Duration.zero, Duration(microseconds: 500)]) {
      test('a heartbeat of $none is none, not one without a pause', () async {
        final source = StreamController<Object?>();
        addTearDown(source.close);
        final lines = <String>[];
        final reading = sseStream(
          source.stream,
          heartbeat: none,
        ).listen((chunk) => lines.add(utf8.decode(chunk)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await reading.cancel();
        expect(lines, isNot(contains(contains('keep-alive'))));
        expect(lines.length, lessThan(2), reason: 'what opens the stream');
      });
    }

    test('an idle stream sends heartbeats', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final (_, chunks) = await open(client, '/api/quiet');
      expect(await readUntil(chunks, ': keep-alive\n\n'), contains('keep'));
    });

    test(
      'shutdown ends open streams instead of waiting for the timeout',
      () async {
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final (_, chunks) = await open(client, '/api/events');
        source.add('x');
        await readUntil(chunks, 'data: x');
        final watch = Stopwatch()..start();
        await engine.stop();
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(await readToEnd(chunks), contains('data: </stream>'));
      },
    );

    test('WebSocket routes upgrade after their middleware', () async {
      final socket = await WebSocket.connect(ws('/api/rooms/lobby'));
      final messages = StreamIterator(socket.cast<String>());
      expect(await messages.moveNext(), isTrue);
      expect(messages.current, 'joined lobby');
      socket.add('hi');
      expect(await messages.moveNext(), isTrue);
      expect(messages.current, 'echo: hi');
      expect(engine.openWebSockets, 1);
      await socket.close();

      // The middleware runs first and shares its scope with the handler.
      await expectLater(
        WebSocket.connect(ws('/api/private')),
        throwsA(isA<WebSocketException>()),
      );
      final allowed = await WebSocket.connect(
        ws('/api/private'),
        headers: {'x-allowed': 'teo'},
      );
      expect(await allowed.first, 'hello teo');
      await allowed.close();
    });

    test(
      "a frame above the route's payload limit fails the connection",
      () async {
        final tiny = await WebSocket.connect(ws('/api/tiny'));
        tiny.add('small');
        final replies = StreamIterator(tiny.cast<String>());
        expect(await replies.moveNext(), isTrue);
        expect(replies.current, 'got 5');
        // 100 bytes against a 16-byte limit: dart:io fails the connection as
        // the frame header arrives, before any of it is buffered.
        tiny.add('x' * 100);
        expect(
          await replies.moveNext(),
          isFalse,
          reason: 'closed by the server',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (engine.openWebSockets != 0 &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(engine.openWebSockets, 0);
        await tiny.close();
        // Still serving, and a route without a limit of its own takes 1 MiB.
        final lobby = await WebSocket.connect(ws('/api/rooms/lobby'));
        final messages = StreamIterator(lobby.cast<String>());
        expect(await messages.moveNext(), isTrue);
        lobby.add('y' * 100000);
        expect(await messages.moveNext(), isTrue);
        expect(messages.current, startsWith('echo: yyy'));
        await lobby.close();
      },
    );

    test('a plain request to a WebSocket route is 426', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final (response, _) = await open(client, '/api/rooms/lobby');
      expect(response.statusCode, 426);
      expect(response.headers.value('upgrade'), 'websocket');
      // In process too.
      (await TestClient(app).get('/api/rooms/lobby')).assertStatus(426);
    });

    test('WebSocket routes are marked and left out of OpenAPI', () {
      final routes = app.router.routes;
      final rooms = routes.singleWhere((r) => r.path == '/api/rooms/{room}');
      expect(rooms.isWebSocket, isTrue);
      expect(
        routes.singleWhere((r) => r.path == '/api/events').isWebSocket,
        isFalse,
      );
      final paths = buildOpenApi(routes)['paths']! as Map<String, Object?>;
      expect(paths.keys, contains('/api/events'));
      expect(paths.keys, isNot(contains('/api/rooms/{room}')));
    });

    test('shutdown closes WebSockets with 1001 (going away)', () async {
      final socket = await WebSocket.connect(ws('/api/rooms/a'));
      addTearDown(socket.close);
      final done = socket.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await engine.stop();
      await done;
      expect(socket.closeCode, WebSocketStatus.goingAway);
    });

    test('an SSE client that stops reading is ended with retry: instead of '
        'queueing for it (#150)', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final (_, chunks) = await open(client, '/api/slow');
      // The iterator reads no further: the client stops reading here.
      await readUntil(chunks, ':\n\n');
      final slow = app.container.make<SlowClients>();
      final event = 'x' * 16384;
      // The source keeps being read; what the client does not take is
      // counted, and when it stays past 64 KiB, or comes to four times
      // that, the stream ends and the source goes.
      for (var i = 0; i < 20000 && !cancelled.isCompleted; i++) {
        source.add(event);
        await Future<void>.delayed(Duration.zero);
      }
      expect(cancelled.isCompleted, isTrue, reason: 'source cancelled');
      expect(slow.count(SlowClients.sse), 1);
      final rest = await readToEnd(chunks);
      expect(rest, endsWith('retry: 1000\n\n'));
      expect(rest, isNot(contains('</stream>')));
    });

    test('an event larger than the limit, or several at once, reach a client '
        'that reads', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final (_, chunks) = await open(client, '/api/slow');
      await readUntil(chunks, ':\n\n');
      final slow = app.container.make<SlowClients>();
      // The route's limit is 64 KiB. Each has room in the socket's buffer.
      source.add('${'a' * 100000}-one');
      await readUntil(chunks, '-one\n\n');
      source
        ..add('b' * 40000)
        ..add('${'c' * 40000}-two');
      await readUntil(chunks, '-two\n\n');
      source.add('three');
      await readUntil(chunks, 'three\n\n');
      expect(slow.count(SlowClients.sse), 0);
      expect(cancelled.isCompleted, isFalse);
      await source.close();
      expect(await readToEnd(chunks), 'event: update\ndata: </stream>\n\n');
    });

    test('a source that never lets the event loop turn is held at four times '
        'the limit while a client is behind', () async {
      var made = 0;
      Stream<Object?> endless() async* {
        while (made < 100000) {
          made++;
          yield 'x' * 1000;
        }
      }

      final body = sseStream(
        endless(),
        heartbeat: null,
        maxBufferedBytes: 10000,
      ).listen((_) {})..pause();
      await pumpEventQueue();
      expect(made, lessThan(45));
      await body.cancel();

      // Nor does it take a burst of one turn.
      var taken = 0;
      final burst = StreamController<Object?>(sync: true);
      final stalled = sseStream(
        burst.stream,
        heartbeat: null,
        maxBufferedBytes: 10000,
      ).listen((_) {})..pause();
      await pumpEventQueue();
      while (taken < 100000 && burst.hasListener) {
        taken++;
        burst.add('x' * 1000);
      }
      expect(taken, lessThan(45));
      await stalled.cancel();
      await burst.close();
    });

    test('finished SSE streams leave no DrainSignal listener (#150)', () async {
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      for (var i = 0; i < 5; i++) {
        final (_, chunks) = await open(client, '/api/burst');
        expect(await readToEnd(chunks), contains('</stream>'));
      }
      expect(app.drainSignal.listenerCount, 0);
    });

    test('a WebSocket client that stops reading is closed with 1008 instead '
        'of queueing for it (#150)', () async {
      final socket = await WebSocket.connect(ws('/api/flood'));
      final received = socket.listen((_) {});
      received.pause();
      while (flooded == null) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final server = flooded!;
      final slow = app.container.make<SlowClients>();
      final frame = 'y' * 16384;
      for (
        var i = 0;
        i < 20000 && slow.count(SlowClients.webSocket) == 0;
        i++
      ) {
        server.add(frame);
        await Future<void>.delayed(Duration.zero);
      }
      expect(slow.count(SlowClients.webSocket), 1);
      // Later frames are dropped, not queued or thrown.
      server.add(frame);
      expect((server as BufferedWebSocket).bufferedBytes, 0);
      received.resume();
      await received.asFuture<void>().timeout(const Duration(seconds: 10));
      expect(socket.closeCode, WebSocketStatus.policyViolation);
      expect(socket.closeReason, 'Slow consumer');
      await received.cancel();
      await socket.close();
      await server.close();
    });
  });
}
