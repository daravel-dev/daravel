import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
// The guard's counts, for tests; not part of the public library.
import 'package:daravel/src/http/websocket_stats.dart';
import 'package:test/test.dart';

import '../support/in_time.dart';
import 'support/raw_ws_client.dart';
import 'support/websocket_counts.dart';

/// Every way a WebSocket session ends, whatever its handler was doing and
/// whatever the guard held then, releases what the session held: each
/// cell of (how it ends) x (what the handler does) x (what the guard
/// holds) ends the session, closes its socket and brings every count back
/// to zero. A search over the states, not a list of the paths we know.
void main() {
  tearDown(expectWebSocketCountsReleased);

  /// The lengths of the messages the handler of `/resume-after-close` got,
  /// and the close code it saw at its end.
  final got = <int>[];
  var ended = Completer<int?>();
  setUp(() {
    got.clear();
    ended = Completer<int?>();
  });

  /// The pending graces, once they are none or [within] passed.
  Future<int> gracesWithin(Duration within) async {
    final deadline = DateTime.now().add(within);
    var graces = WebSocketGuardStats.toJson()['graces']!;
    while (graces != 0 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      graces = WebSocketGuardStats.toJson()['graces']!;
    }
    return graces;
  }

  // A close grace five times the default: long enough to see the guard stop
  // at its bound on a loaded machine, short enough for a test to wait it
  // out (once `done` completed, which takes at most its 10 s give-up)
  // before the next test counts graces.
  const longGrace = Duration(seconds: 5);
  const longGraceEnds = Duration(seconds: 16);

  /// Waits out a long grace once the client went: the server may arm it
  /// only when it sees the client's reset (within three seconds), then it
  /// runs for [grace]. What is left: 0 when none stays.
  Future<int> longGraceLeft([Duration grace = longGrace]) async {
    final armedBy = DateTime.now().add(const Duration(seconds: 3));
    while (WebSocketGuardStats.toJson()['graces']! == 0 &&
        DateTime.now().isBefore(armedBy)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return gracesWithin(grace + (longGraceEnds - longGrace));
  }

  const handlers = ['never', 'late', 'reads', 'paused', 'resumes'];
  // The rest of a chunk unparsed, sent in one write or in many small ones;
  // held over the limit; a message being assembled.
  const holds = ['tail', 'tail-pieces', 'held', 'assembling'];
  const ends = [
    'client-close',
    'client-gone',
    'server-close',
    'overflow',
    'stop',
    'violation',
    'cancel',
    // Two ends, one after the other.
    'violation+stop',
    'overflow+client-gone',
    'server-close+cancel',
  ];

  /// Waits until the guard holds what the client of the cell sent, [hold]
  /// (a handler that reads leaves it nothing to hold: until it was read).
  /// The cell is about that moment, and on a busy machine it comes later
  /// than any fixed delay. Ten seconds at most: the checks say what is
  /// missing.
  Future<Duration> arrived(String handler, String hold) async {
    final watch = Stopwatch()..start();
    final count = switch (hold) {
      _ when handler == 'reads' => 'chunkPeak',
      'tail' || 'tail-pieces' => 'unparsedPeak',
      'held' => 'heldPeak',
      _ => 'assemblingPeak',
    };
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (WebSocketGuardStats.toJson()[count] == 0 &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return watch.elapsed;
  }

  /// How long the handler of a cell waited until the guard held its data.
  var arrival = Duration.zero;

  /// What a handler of [kind] does with [socket], once the guard holds
  /// [hold] when given; [end] is how the session ends (two ends joined by
  /// `+`), the handler's part of it.
  Future<void> handle(
    WebSocket socket,
    String kind,
    String end,
    String? hold,
  ) async {
    StreamSubscription<dynamic>? reading;
    if (kind == 'reads') {
      reading = socket.listen((_) {});
    } else if (kind == 'paused' || kind == 'resumes') {
      reading = socket.listen((_) {})..pause();
    }
    if (hold != null) {
      arrival = await arrived(kind, hold);
    }
    final done = socket.done;
    if (end.contains('server-close')) {
      Timer(const Duration(milliseconds: 300), () {
        unawaited(socket.close(4001).then<void>((_) {}, onError: (_) {}));
      });
    }
    if (end.contains('overflow')) {
      unawaited(() async {
        // Once what the client sent was held (and a rest left unparsed).
        await Future<void>.delayed(const Duration(milliseconds: 300));
        while (socket.readyState == WebSocket.open) {
          socket.add(Uint8List(64 << 10));
          await Future<void>.delayed(Duration.zero);
        }
      }());
    }
    switch (kind) {
      case 'never' || 'reads' || 'paused':
        break;
      case 'late':
        await Future<void>.delayed(const Duration(milliseconds: 150));
        reading = socket.listen((_) {});
      case 'resumes':
        Timer(const Duration(milliseconds: 600), () => reading?.resume());
    }
    if (end.contains('cancel')) {
      Timer(const Duration(milliseconds: 300), () {
        reading ??= socket.listen((_) {});
        unawaited(reading!.cancel());
      });
    }
    await done.then<void>((_) {}, onError: (Object _) {});
    await reading?.cancel();
  }

  Future<(Application, ServerEngine)> serve({Duration? closeGrace}) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) => router
            ..ws(
              '/end',
              (socket, request) => handle(
                socket,
                request.uri.queryParameters['handler']!,
                request.uri.queryParameters['end']!,
                request.uri.queryParameters['hold'],
              ),
              compress: false,
              maxPayloadBytes: 1 << 20,
              maxBufferedBytes: 256 << 10,
            )
            // What is held is bounded by the message limit when it is
            // under 64 KiB: 16 KiB here, so the guard stops in the middle
            // of a chunk whatever size the system reads in (64 KiB on
            // Windows, more elsewhere), and the rest is left unparsed.
            ..ws(
              '/end16',
              (socket, request) => handle(
                socket,
                request.uri.queryParameters['handler']!,
                request.uri.queryParameters['end']!,
                request.uri.queryParameters['hold'],
              ),
              compress: false,
              maxPayloadBytes: 16 << 10,
              maxBufferedBytes: 256 << 10,
            )
            ..ws(
              '/overflow-on-first',
              (socket, request) async {
                // Stops reading at the client's first message and sends
                // until the client, which does not read, overflows.
                late final StreamSubscription<dynamic> reading;
                reading = socket.listen((_) {
                  reading.pause();
                  unawaited(() async {
                    while (socket.readyState == WebSocket.open) {
                      socket.add(Uint8List(16 << 10));
                      await Future<void>.delayed(Duration.zero);
                    }
                  }());
                });
                await socket.done.then<void>((_) {}, onError: (Object _) {});
                await reading.cancel();
              },
              compress: false,
              maxPayloadBytes: 2 << 20,
              maxBufferedBytes: 64 << 10,
            )
            ..ws(
              '/close-on-first',
              (socket, request) async {
                // Closes at the client's first message, and reads on.
                final first = Completer<void>();
                final reading = socket.listen(
                  (_) => first.isCompleted ? null : first.complete(),
                  onDone: () => first.isCompleted ? null : first.complete(),
                );
                await first.future;
                await socket.close(1000, 'bye');
                await socket.done.then<void>((_) {}, onError: (Object _) {});
                await reading.cancel();
              },
              compress: false,
              maxPayloadBytes: 2 << 20,
            )
            ..ws(
              '/queue-then-close',
              (socket, request) async {
                // At the client's first message: 768 KiB queued, then the
                // close; it reads on (and drops) what the client sends.
                final first = Completer<void>();
                final reading = socket.listen(
                  (_) => first.isCompleted ? null : first.complete(),
                  onDone: () => first.isCompleted ? null : first.complete(),
                );
                await first.future;
                for (var i = 0; i < 12; i++) {
                  socket.add(Uint8List(64 << 10));
                }
                await socket.close(1000, 'bye');
                await socket.done.then<void>((_) {}, onError: (Object _) {});
                await reading.cancel();
              },
              compress: false,
              maxPayloadBytes: 8 << 20,
              maxBufferedBytes: 2 << 20,
            )
            ..ws('/close-then-cancel', (socket, request) async {
              // Closes at the client's first message, then cancels its
              // subscription while the close waits for the answer.
              final first = Completer<void>();
              late final StreamSubscription<dynamic> reading;
              reading = socket.listen(
                (_) => first.isCompleted ? null : first.complete(),
              );
              await first.future;
              unawaited(socket.close(1000).then<void>((_) {}, onError: (_) {}));
              await reading.cancel();
              await socket.done.then<void>((_) {}, onError: (Object _) {});
            }, compress: false)
            ..ws('/resume-after-close', (socket, request) async {
              // Pauses at once; resumes after closing from the server.
              final reading = socket.listen((m) => got.add('$m'.length))
                ..pause();
              await Future<void>.delayed(const Duration(milliseconds: 300));
              unawaited(socket.close(4001).then<void>((_) {}, onError: (_) {}));
              await Future<void>.delayed(const Duration(milliseconds: 80));
              reading.resume();
              await socket.done.then<void>((_) {}, onError: (Object _) {});
              await Future<void>.delayed(const Duration(milliseconds: 200));
              await reading.cancel();
              ended.complete(socket.closeCode);
            }, compress: false),
        )
        .create();
    await app.boot();
    final engine = ServerEngine(
      app,
      const ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        shutdownTimeout: Duration(seconds: 2),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
      webSocketCloseGrace: closeGrace,
    );
    await engine.start();
    return (app, engine);
  }

  /// [messages] text messages of [size] bytes, each in three fragments, in
  /// one buffer: held past the limit, the rest of a chunk left unparsed.
  Uint8List fragmented(int messages, {int size = 24 << 10}) {
    final all = BytesBuilder(copy: false);
    for (var i = 0; i < messages; i++) {
      final text = utf8.encode('$i:'.padRight(size, 'x'));
      final third = text.length ~/ 3;
      all
        ..add(RawWsClient.frame(0x1, text.sublist(0, third), fin: false))
        ..add(
          RawWsClient.frame(0x0, text.sublist(third, 2 * third), fin: false),
        )
        ..add(RawWsClient.frame(0x0, text.sublist(2 * third)));
    }
    return all.takeBytes();
  }

  Uint8List data(String hold) => switch (hold) {
    // To `/end16`: 12 KiB messages, held past 16 KiB in the first chunk.
    'tail' || 'tail-pieces' => fragmented(40, size: 12 << 10),
    'held' => fragmented(3),
    // A message begun and never finished.
    _ => RawWsClient.frame(0x1, Uint8List(10 << 10), fin: false),
  };

  for (final end in ends) {
    for (final handler in handlers) {
      for (final hold in holds) {
        test(
          '$end, handler $handler, guard holding $hold: the session ends '
          'and holds nothing',
          () => expectInTime(() async {
            final (app, engine) = await serve();
            try {
              WebSocketGuardStats.reset();
              final tail = hold.startsWith('tail');
              final route = tail ? '/end16' : '/end';
              final client = await RawWsClient.connect(
                engine.port!,
                '$route?handler=$handler&end=$end&hold=$hold',
              );
              if (end.contains('overflow')) {
                client.pauseReading();
              }
              final bytes = data(hold);
              if (hold == 'tail-pieces') {
                for (var at = 0; at < bytes.length; at += 1024) {
                  client.socket.add(
                    Uint8List.sublistView(
                      bytes,
                      at,
                      min(at + 1024, bytes.length),
                    ),
                  );
                }
              } else {
                client.socket.add(bytes);
              }
              // TCP holds the client back when the handler does not read:
              // the flush does not complete then, and nothing more can be
              // sent until it does.
              final flushed = client.socket.flush().then<bool>(
                (_) => true,
                onError: (Object _) => false,
              );
              await flushed.timeout(
                const Duration(seconds: 1),
                onTimeout: () => false,
              );
              await arrived(handler, hold);
              await Future<void>.delayed(const Duration(milliseconds: 200));
              Future<bool> sent(List<int> frame) async {
                if (!await flushed.timeout(
                  const Duration(seconds: 10),
                  onTimeout: () => false,
                )) {
                  return false;
                }
                client.socket.add(frame);
                return true;
              }

              var reached = true;
              final compound = end.contains('+');
              switch (end) {
                case 'client-close':
                  reached = await sent(
                    RawWsClient.frame(0x8, const [0x03, 0xE8]),
                  );
                case 'client-gone':
                  client.socket.destroy();
                case 'stop':
                  await engine.stop();
                case 'violation':
                  // A frame of a reserved opcode.
                  reached = await sent(RawWsClient.frame(0x3, const []));
                case 'cancel':
                  // A handler that cancels keeps the socket: the client is
                  // read on, and its close ends the session.
                  await Future<void>.delayed(const Duration(milliseconds: 400));
                  reached = await sent(
                    RawWsClient.frame(0x8, const [0x03, 0xE8]),
                  );
                case 'violation+stop':
                  await sent(RawWsClient.frame(0x3, const []));
                  await Future<void>.delayed(const Duration(milliseconds: 100));
                  await engine.stop();
                case 'overflow+client-gone':
                  // The handler's sends overflow from 300 ms on (the client
                  // does not read), and the session is closed as a slow
                  // client's; then the client goes.
                  await Future<void>.delayed(const Duration(milliseconds: 600));
                  client.socket.destroy();
                case 'server-close+cancel':
                  // Both the handler's (300 ms): nothing from the client.
                  break;
              }
              // A handler that pauses for good keeps its session: while it
              // holds what the client sent, the client's close or going away
              // waits behind it, and while TCP is held back what the client
              // sends next is not read, or cannot even be sent (documented).
              // A violation the guard reads ends it all the same. The server
              // ending the session releases everything; each pair of ends has
              // one from the server.
              final stuck =
                  !compound &&
                  (!reached ||
                      (handler == 'paused' &&
                          (end == 'client-close' ||
                              end == 'client-gone' ||
                              (end == 'violation' && hold != 'assembling'))));
              if (stuck) {
                await Future<void>.delayed(const Duration(seconds: 1));
                expect(engine.openWebSockets, 1, reason: 'kept while paused');
                await engine.stop();
              }
              final deadline = DateTime.now().add(const Duration(seconds: 15));
              while (engine.openWebSockets > 0 &&
                  DateTime.now().isBefore(deadline)) {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
              expect(engine.openWebSockets, 0, reason: 'the session ended');
              // Within the grace the server's side of the socket closes (seen
              // once the client reads again).
              if (end.contains('overflow')) {
                client.resumeReading();
              }
              final closed = DateTime.now().add(const Duration(seconds: 8));
              while (!client.ended && DateTime.now().isBefore(closed)) {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
              if (!end.contains('client-gone')) {
                expect(client.ended, isTrue, reason: 'the socket was closed');
              }
              client.socket.destroy();
              await expectWebSocketCountsReleased();
              final counts = WebSocketGuardStats.toJson();
              expect(counts['pinned'], 0);
              if (tail && handler != 'reads') {
                // The cell is what it says: a rest of a chunk was left
                // unparsed, on every system.
                expect(
                  counts['unparsedPeak'],
                  greaterThan(0),
                  reason: 'a tail',
                );
              }
              // No timer of the session is left either: the socket is gone.
              expect(await gracesWithin(const Duration(seconds: 7)), 0);
              // What the client sent reached the guard by itself, well before
              // [arrived] gives up. The handler waits for it, so the bound
              // orders nothing: 6 ms alone, up to 427 ms on a busy machine.
              return late(arrival, const Duration(seconds: 2), 'the data');
            } finally {
              await engine.stop();
              await app.shutdown();
            }
          }),
          timeout: const Timeout(Duration(minutes: 3)),
        );
      }
    }
  }

  // After a close handshake the client's end destroys the socket at once,
  // its grace timer with it. After a violation the session ends only when
  // the grace (1 s) destroys the socket, the client's end notwithstanding:
  // bounded by it, not at once.
  for (final (end, frame, code, within) in [
    (
      'a close handshake',
      RawWsClient.frame(0x8, const [0x03, 0xE8]),
      1000,
      const Duration(milliseconds: 400),
    ),
    (
      'a violation',
      RawWsClient.frame(0x3, const []),
      1002,
      const Duration(milliseconds: 1500),
    ),
  ]) {
    test('a session that ends with $end keeps no grace timer once the '
        'client closed its connection (within $within)', () async {
      final (app, engine) = await serve();
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/end?handler=reads&end=client-close',
        );
        client.send(0x1, utf8.encode('hello'));
        client.socket.add(frame);
        expect(await client.closeFrame(), code);
        await client.socket.close();
        final watch = Stopwatch()..start();
        expect(await gracesWithin(within), 0);
        expect(watch.elapsed, lessThanOrEqualTo(within + _slack));
        expect(engine.openWebSockets, 0);
        client.socket.destroy();
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    });
  }

  // A client that sends on after this side closed, or after it was closed
  // as a slow client: what is read from then on is bounded (4 MiB, about
  // what can be in flight), then reading stops until the grace ends the
  // socket, instead of it being read and parsed at the client's rate for
  // the whole grace.
  for (final (name, path, drains) in [
    ('the server closed', '/close-on-first', true),
    ('it was closed as a slow client', '/overflow-on-first', false),
  ]) {
    test('a client that sends 50 MiB after $name is read for at most 4 MiB '
        'more, then cut off', () async {
      final (app, engine) = await serve();
      try {
        final client = await RawWsClient.connect(engine.port!, path);
        if (!drains) {
          client.pauseReading();
        }
        final before = WebSocketGuardStats.toJson()['readWhileEnding'] ?? 0;
        // Sends on at once after its first message, without answering.
        client.send(0x1, utf8.encode('go'));
        final frame = RawWsClient.frame(0x2, Uint8List(64 << 10));
        final mebibyte = BytesBuilder(copy: false);
        for (var i = 0; i < 16; i++) {
          mebibyte.add(frame);
        }
        final batch = mebibyte.takeBytes();
        var gone = false;
        unawaited(
          client.socket.done.then<void>(
            (_) => gone = true,
            onError: (Object _) => gone = true,
          ),
        );
        var flushed = 0;
        for (var i = 0; i < 50 && !gone; i++) {
          try {
            client.socket.add(batch);
            await client.socket.flush().timeout(const Duration(seconds: 2));
            flushed += batch.length;
          } on Object {
            break; // Cut off, or held back.
          }
        }
        final read =
            (WebSocketGuardStats.toJson()['readWhileEnding'] ?? 0) - before;
        expect(flushed, lessThan(50 << 20), reason: 'cut off, not read on');
        // Only up to the bound is taken from what the system hands over.
        expect(read, lessThanOrEqualTo(4 << 20));
        client.socket.destroy();
        expect(await gracesWithin(const Duration(seconds: 2)), 0);
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));
  }

  test('200 sessions ended by a violation whose clients cut the connection '
      'leave no grace timer', () async {
    // A grace that cannot run out while the test looks: each one is gone
    // because the client's reset destroyed its socket, however late a
    // loaded machine sees the reset (Windows CI took over 300 ms).
    final (app, engine) = await serve(closeGrace: const Duration(seconds: 30));
    try {
      for (var i = 0; i < 200; i++) {
        final client = await RawWsClient.connect(
          engine.port!,
          '/end?handler=reads&end=client-close',
        );
        client.socket.add(RawWsClient.frame(0x3, const []));
        await client.socket.flush();
        // Cut 2 ms after the violation, its close frame unread.
        await Future<void>.delayed(const Duration(milliseconds: 2));
        client.socket.destroy();
      }
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (engine.openWebSockets > 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(engine.openWebSockets, 0);
      // Every socket is gone: no timer of theirs is left, well before
      // the grace could have run out.
      expect(await gracesWithin(const Duration(seconds: 5)), 0);
      await expectWebSocketCountsReleased();
    } finally {
      await engine.stop();
      await app.shutdown();
    }
  }, timeout: const Timeout(Duration(seconds: 120)));

  // On Windows the end of the client's stream can be read before this
  // side's close completed (the write's completion comes later than the
  // read): the WebSocket's `done` comes after the TCP end, not before it
  // as it mostly does elsewhere. Simulated here on any system: the
  // upgraded WebSocket's `done` waits for its stream to end too.
  for (final (name, cut) in [
    ('half-close', false),
    ('cut the connection', true),
  ]) {
    test('sessions ended by a violation whose clients $name before the '
        "server's close completed leave no grace timer", () async {
      ServerEngine.webSocketUpgradeOverride =
          (
            request, {
            compression = CompressionOptions.compressionDefault,
            maxPayloadLength,
          }) async => _DoneAfterEnd(
            await WebSocketTransformer.upgrade(
              request,
              compression: compression,
            ),
          );
      addTearDown(() => ServerEngine.webSocketUpgradeOverride = null);
      final (app, engine) = await serve();
      try {
        for (var i = 0; i < 20; i++) {
          final client = await RawWsClient.connect(
            engine.port!,
            '/end?handler=reads&end=client-close',
          );
          client.socket.add(RawWsClient.frame(0x3, const []));
          if (cut) {
            await client.socket.flush();
            client.socket.destroy();
          } else {
            // Its close frame unread, the connection kept for reading.
            addTearDown(client.socket.destroy);
            unawaited(
              client.socket.close().then<void>((_) {}, onError: (_) {}),
            );
          }
        }
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (engine.openWebSockets > 0 && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(engine.openWebSockets, 0);
        // The client's stream ended, then the session: nothing more can
        // arrive, so nothing waits out the grace (1 s; this looks well
        // before).
        expect(await gracesWithin(const Duration(milliseconds: 300)), 0);
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    });
  }

  test('a handler that resumes after the server closed gets none of what it '
      'had not read, and no close code', () async {
    final (app, engine) = await serve();
    try {
      final client = await RawWsClient.connect(
        engine.port!,
        '/resume-after-close',
      );
      client.socket.add(fragmented(40));
      await client.socket.flush().timeout(
        const Duration(seconds: 1),
        onTimeout: () {},
      );
      expect(await ended.future.timeout(const Duration(seconds: 15)), isNull);
      expect(got, isEmpty);
      client.socket.destroy();
      await expectWebSocketCountsReleased();
      expect(WebSocketGuardStats.toJson()['pinned'], 0);
    } finally {
      await engine.stop();
      await app.shutdown();
    }
  });

  // The table of how a session ends (closing, a violation, the session
  // over), cell by cell; the open state is the matrix above.
  group('closing table', () {
    const bound = 4 << 20;

    /// The close grace of the closing-past-the-bound cases: ten times the
    /// default, so neither a client that reads late nor one that sends
    /// slowly on a loaded runner sees the connection reset before the
    /// guard stopped at the bound and the client read what was queued.
    const closingGrace = Duration(seconds: 10);

    /// Sends [frames] binary frames of 64 KiB, one message in fragments,
    /// until [enough] says so (the server stopped reading); whether one
    /// was held back for 5 s, the socket then taking nothing more.
    Future<bool> sendFragmented(
      RawWsClient client,
      int frames, {
      required bool Function() enough,
    }) async {
      final payload = Uint8List(64 << 10);
      for (var i = 0; i < frames && !enough(); i++) {
        final opcode = i == 0 ? 0x2 : 0x0;
        try {
          client.socket.add(
            RawWsClient.frame(opcode, payload, fin: i == frames - 1),
          );
          await client.socket.flush().timeout(const Duration(seconds: 5));
        } on Object {
          return true;
        }
      }
      return false;
    }

    /// The data bytes and the close code the client got, until the close
    /// or until nothing came for 10 s.
    Future<(int, int?)> drain(RawWsClient client) async {
      var bytes = 0;
      while (true) {
        final WsFrame frame;
        try {
          frame = await client.next();
        } on Object {
          return (bytes, null);
        }
        if (frame.opcode == 0x8) {
          return (bytes, frame.closeCode);
        }
        if (frame.opcode < 0x8) {
          bytes += frame.payload.length;
        }
      }
    }

    int readSinceDone() => WebSocketGuardStats.toJson()['readWhileEnding'] ?? 0;

    /// Waits (at most 10 seconds) until [count] bytes were read since
    /// [before].
    Future<void> untilRead(int before, int count) async {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (readSinceDone() - before < count &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    for (final (name, paused, waitFirst) in [
      ('while the client reads', false, false),
      ('while the client does not read, then reads', true, false),
      ('with the close already queued', true, true),
    ]) {
      test(
        'closing x past the bound ($name): the client gets what was '
        'queued and the close, as on main; reading stops, no reset',
        () async {
          // A grace longer than the client's pause below and than its
          // sending: the connection stays until it read everything (and
          // the guard was seen to stop at the bound).
          final (app, engine) = await serve(closeGrace: closingGrace);
          Timer? readBy;
          try {
            final client = await RawWsClient.connect(
              engine.port!,
              '/queue-then-close',
            );
            if (paused) {
              client.pauseReading();
            }
            var reading = !paused;
            // When each step happened (#808: on macOS the client once got
            // none of what was queued; the timeline says which wait ran
            // long).
            final clock = Stopwatch()..start();
            final timeline = <String>[];
            void mark(String what) => timeline.add('${clock.elapsed} $what');
            addTearDown(() => printOnFailure(timeline.join('\n')));
            void read() {
              if (!reading) {
                reading = true;
                mark('the client reads');
                client.resumeReading();
              }
            }

            final before = readSinceDone();
            client.send(0x1, utf8.encode('go'));
            // What the server queued waits for a client that does not read
            // only within the 5 s a close gives queued frames: halfway the
            // client reads again, whatever it is still sending (on a loaded
            // runner the 5 MiB below can take seconds, and the queue was
            // dropped).
            readBy = Timer(const Duration(milliseconds: 2500), read);
            if (waitFirst) {
              await Future<void>.delayed(const Duration(milliseconds: 200));
            }
            // 5 MiB in fragments, under the message limit: past the bound.
            mark('sending');
            final heldBack = await sendFragmented(
              client,
              80,
              enough: () => readSinceDone() - before >= bound,
            );
            mark('sent (held back: $heldBack)');
            if (waitFirst) {
              // Sent once the close is queued, all of it is counted: the
              // server reads on (the session's end does not stop it, only
              // the grace does) to the bound, and no further.
              await untilRead(before, bound);
              mark('the server read ${readSinceDone() - before} bytes');
              expect(readSinceDone() - before, bound);
              // Still sending once the server stopped there (with smaller
              // buffers than Linux's what is past the bound is still in
              // flight then, the last flush given up), the client reads
              // only after: what was queued, and the close, still reach
              // it; nothing past the bound resets the connection while
              // they wait in the server's send buffer.
              for (var i = 0; !heldBack && i < 2; i++) {
                try {
                  client.send(0x2, Uint8List(1 << 10));
                  await client.socket.flush().timeout(
                    const Duration(milliseconds: 500),
                  );
                } on Object {
                  break; // Held back: what was sent stays in flight.
                }
                await Future<void>.delayed(const Duration(milliseconds: 150));
              }
              expect(readSinceDone() - before, bound);
            }
            read();
            final (bytes, close) = await drain(client);
            mark('drained: $bytes bytes, close $close');
            expect(bytes, 12 * (64 << 10), reason: 'everything queued');
            expect(close, 1000);
            if (!waitFirst) {
              // Sent at once with `go`, the first read (4 MiB at once on
              // Linux) may hold most of it before the server starts
              // closing, not counted: only the upper bound holds.
              expect(readSinceDone() - before, lessThanOrEqualTo(bound));
            }
            client.socket.destroy();
            expect(await longGraceLeft(closingGrace), 0);
          } finally {
            readBy?.cancel();
            await engine.stop();
            await app.shutdown();
          }
        },
        timeout: const Timeout(Duration(seconds: 90)),
      );
    }

    test('closing x past the bound, the client sending on: the graces end '
        'the socket within 11 s of the close', () async {
      final (app, engine) = await serve();
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/close-on-first',
        );
        final watch = Stopwatch()..start();
        client.send(0x1, utf8.encode('go'));
        final payload = RawWsClient.frame(0x2, Uint8List(64 << 10));
        while (!client.ended && watch.elapsed < const Duration(seconds: 20)) {
          try {
            client.socket.add(payload);
            await client.socket.flush().timeout(
              const Duration(milliseconds: 500),
            );
          } on TimeoutException {
            // Held back: the server stopped reading. Keep trying.
          } on Object {
            break;
          }
        }
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (engine.openWebSockets > 0 && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(engine.openWebSockets, 0);
        expect(await gracesWithin(const Duration(seconds: 13)), 0);
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 11) + const Duration(seconds: 2)),
        );
        client.socket.destroy();
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('closing x sub.cancel(): the client is read on, its close and its '
        'end are seen and end the session', () async {
      final (app, engine) = await serve();
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/close-then-cancel',
        );
        final before = readSinceDone();
        client.send(0x1, utf8.encode('go'));
        expect(await client.closeFrame(), 1000);
        // What it still had to send before its answer: read on, not cut.
        final payload = RawWsClient.frame(0x2, Uint8List(64 << 10));
        for (var i = 0; i < 16; i++) {
          client.socket.add(payload);
          await client.socket.flush().timeout(const Duration(seconds: 2));
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          readSinceDone() - before,
          greaterThanOrEqualTo(16 * (64 << 10)),
          reason: 'TCP still read after the cancel',
        );
        client.send(0x8, const [0x03, 0xE8]);
        await client.socket.flush();
        await client.socket.close();
        final watch = Stopwatch()..start();
        while (engine.openWebSockets > 0 &&
            watch.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(engine.openWebSockets, 0, reason: 'ended by the answer');
        expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
        client.socket.destroy();
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    });

    test('closing, then a violation: one count, never started again; it '
        'stops at the bound', () async {
      // A grace longer than the sending takes on a busy machine. After the
      // default second the server resets the connection, and a client that
      // goes on writing then trips an assertion of `dart:io`.
      final (app, engine) = await serve(closeGrace: closingGrace);
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/close-on-first',
        );
        final before = readSinceDone();
        client.send(0x1, utf8.encode('go'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // 3.875 MiB, a frame of a reserved opcode, then 4 MiB more.
        final payload = Uint8List(64 << 10);
        Future<void> frames(int n, {required int seconds}) async {
          for (var i = 0; i < n; i++) {
            try {
              client.socket.add(RawWsClient.frame(0x2, payload));
              await client.socket.flush().timeout(Duration(seconds: seconds));
            } on Object {
              return;
            }
          }
        }

        await frames(62, seconds: 10);
        client.socket.add(RawWsClient.frame(0x3, const []));
        // The server stops reading in the middle of these.
        await frames(64, seconds: 2);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(readSinceDone() - before, bound, reason: 'one count');
        client.socket.destroy();
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('the close grace the server is given holds the connection: read on '
        'after a violation past the default second', () async {
      final (app, engine) = await serve(closeGrace: longGrace);
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/end?handler=reads&end=client-close',
        );
        final before = readSinceDone();
        client.socket.add(RawWsClient.frame(0x3, const []));
        expect(await client.closeFrame(), 1002);
        // Past the default grace (one second), which would have destroyed
        // the connection: what is sent now is still read.
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        client.socket.add(RawWsClient.frame(0x2, Uint8List(64 << 10)));
        await client.socket.flush();
        await untilRead(before, 64 << 10);
        expect(readSinceDone() - before, greaterThanOrEqualTo(64 << 10));
        client.socket.destroy();
        expect(await longGraceLeft(), 0);
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('a violation x past the bound: reading stops at the bound, the '
        'close frame still goes out', () async {
      // A grace longer than the wait below: the connection stays until the
      // guard was seen to stop at the bound.
      final (app, engine) = await serve(closeGrace: longGrace);
      try {
        final client = await RawWsClient.connect(
          engine.port!,
          '/end?handler=reads&end=client-close',
        );
        final before = readSinceDone();
        client.socket.add(RawWsClient.frame(0x3, const []));
        // The close frame comes first: what follows is read after the
        // violation, all of it. Sent with the violation, a large first read
        // (4 MiB at once on Linux) would take part of it before the server
        // saw the violation, not counted against the bound.
        expect(await client.closeFrame(), 1002);
        final payload = RawWsClient.frame(0x2, Uint8List(64 << 10));
        for (var i = 0; i < 96; i++) {
          try {
            client.socket.add(payload);
            await client.socket.flush().timeout(const Duration(seconds: 2));
          } on Object {
            break;
          }
        }
        // Read on to the bound, then no further.
        await untilRead(before, bound);
        expect(readSinceDone() - before, bound);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(readSinceDone() - before, bound);
        client.socket.destroy();
        expect(await longGraceLeft(), 0);
      } finally {
        await engine.stop();
        await app.shutdown();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}

/// What a wait polled every 20 ms may run over its bound.
const Duration _slack = Duration(milliseconds: 100);

/// [_inner], whose [done] completes once its stream ended as well.
final class _DoneAfterEnd extends Stream<dynamic> implements WebSocket {
  _DoneAfterEnd(this._inner);

  final WebSocket _inner;
  final Completer<void> _ended = Completer<void>();

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    onData,
    onError: onError,
    onDone: () {
      if (!_ended.isCompleted) {
        _ended.complete();
      }
      onDone?.call();
    },
    cancelOnError: cancelOnError,
  );

  @override
  Future<dynamic> get done async {
    final Object? value = await _inner.done;
    await _ended.future;
    return value;
  }

  @override
  void add(dynamic data) => _inner.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<dynamic> addStream(Stream<dynamic> stream) => _inner.addStream(stream);

  @override
  void addUtf8Text(List<int> bytes) => _inner.addUtf8Text(bytes);

  @override
  Future<dynamic> close([int? code, String? reason]) =>
      _inner.close(code, reason);

  @override
  int? get closeCode => _inner.closeCode;

  @override
  String? get closeReason => _inner.closeReason;

  @override
  String get extensions => _inner.extensions;

  @override
  String? get protocol => _inner.protocol;

  @override
  int get readyState => _inner.readyState;

  @override
  Duration? get pingInterval => _inner.pingInterval;

  @override
  set pingInterval(Duration? interval) => _inner.pingInterval = interval;
}
