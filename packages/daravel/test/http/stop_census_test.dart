import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:test/test.dart';

import 'support/slow_to_close.dart';

/// [ServerEngine.stopCensus] on `dart:io`: what the server says became of its
/// connections, against what the clients saw.
void main() {
  late Application app;
  late ServerEngine engine;
  late MemoryHandler log;
  late List<Completer<void>> held;

  setUp(() => held = []);

  Future<int> serve({
    Duration shutdownTimeout = const Duration(seconds: 5),
    Duration drainGrace = const Duration(milliseconds: 100),
    Duration idleTimeout = const Duration(seconds: 60),
    Duration? maxQueueDelay,
    int? maxInFlight,
    int? maxConcurrency,
    int? maxHeaderLineBytes,
    bool shared = true,
  }) async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/ping', (_) => 'pong')
              ..get('/busy', (_) {
                final watch = Stopwatch()..start();
                while (watch.elapsedMilliseconds < 5) {}
                return 'busy';
              })
              ..get('/turn', (_) async {
                await Future<void>.delayed(const Duration(milliseconds: 10));
                return 'done';
              })
              ..get('/hold', (_) async {
                final hold = Completer<void>();
                held.add(hold);
                await hold.future;
                return 'held';
              })
              ..post('/ignores', (_) => 'not read')
              ..post(
                '/large',
                (_) => Response.bytes(
                  Uint8List(64 << 20),
                  contentType: 'application/octet-stream',
                ),
              )
              ..post('/ignores/{size}', (request) async {
                final hold = Completer<void>();
                held.add(hold);
                await hold.future;
                return Response.bytes(
                  Uint8List(int.parse(request.routeParams['size']!)),
                  contentType: 'application/octet-stream',
                );
              })
              ..get('/defers', (request) {
                request.defer(() {
                  final hold = Completer<void>();
                  held.add(hold);
                  return hold.future;
                });
                return 'done';
              })
              // More than the buffers of the system take.
              ..get(
                '/large',
                (_) => Response.bytes(
                  Uint8List(64 << 20),
                  contentType: 'application/octet-stream',
                ),
              )
              ..get(
                '/breaks',
                (_) => Response.stream(() async* {
                  yield utf8.encode('begun');
                  final hold = Completer<void>();
                  held.add(hold);
                  await hold.future;
                  throw StateError('no more');
                }(), contentType: 'text/plain'),
              )
              ..get(
                '/parts',
                (_) => Response.stream(() async* {
                  yield utf8.encode('begun');
                  final hold = Completer<void>();
                  held.add(hold);
                  await hold.future;
                  yield utf8.encode(' and done');
                }(), contentType: 'text/plain'),
              )
              ..post('/reads', (request) async {
                return '${(await request.bytes()).length}';
              })
              ..ws('/ws', (socket, _) => socket.add('hello'));
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: ServeOptions.ioEngine,
        shutdownTimeout: shutdownTimeout,
        drainGrace: drainGrace,
        idleTimeout: idleTimeout,
        maxQueueDelay: maxQueueDelay,
        maxInFlight: maxInFlight,
        maxConcurrency: maxConcurrency,
        maxHeaderLineBytes: maxHeaderLineBytes,
        shared: shared,
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [log = MemoryHandler()]),
    );
    await engine.start();
    addTearDown(() => engine.stop(force: true));
    return engine.port!;
  }

  /// The line of the stop.
  LogRecord line() =>
      log.records.singleWhere((record) => record.context.containsKey('open'));

  /// The census of the stop that has ended: the ends that are not zero. Every
  /// connection has one, and the line in the log says the same.
  Map<String, Object?> ends({int unresolved = 0}) {
    final census = engine.stopCensus!;
    final json = census.toJson();
    final named = [for (final name in StopCensus.ends) json[name]! as int]
        .fold(0, (sum, n) => sum + n);
    expect(census.unresolved, unresolved, reason: '$json');
    expect(named + unresolved, census.open! + census.accepted!);
    expect(line().context, json);
    expect(
      line().level,
      census.hasLosses ? LogLevel.warning : LogLevel.info,
      reason: '$json',
    );
    return {
      for (final MapEntry(:key, :value) in json.entries)
        if (StopCensus.ends.contains(key) && value != 0) key: value,
    };
  }

  /// Ends the stop once the server has read all that the clients sent.
  Future<void> settled() =>
      Future<void>.delayed(const Duration(milliseconds: 100));

  test('nobody was there: a line all the same, of zeros', () async {
    await serve();
    await engine.stop();
    expect(ends(), isEmpty);
    expect(engine.stopCensus!.open, 0);
    expect(line().level, LogLevel.info);
    expect(engine.stopCensus!.engine, 'io');
  });

  test('there is none before the stop has ended', () async {
    await serve();
    expect(engine.stopCensus, isNull);
    final stopping = engine.stop();
    expect(engine.stopCensus, isNull);
    await stopping;
    expect(engine.stopCensus, isNotNull);
  });

  test('under a supervisor the engine leaves the line to it', () async {
    // Boots, as a worker does, after it was told.
    final supervised =
        Application.configure(basePath: Directory.systemTemp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .create()
          ..markSupervised();
    await supervised.boot();
    addTearDown(supervised.shutdown);
    log = MemoryHandler();
    final worker = ServerEngine(
      supervised,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: supervised.kernel,
      logger: Logger(handlers: [log]),
    );
    await worker.start();
    await worker.stop();
    expect(worker.stopCensus, isNotNull);
    expect(
      log.records.where((record) => record.context.containsKey('open')),
      isEmpty,
    );
  });

  test('keep-alive: used ones that wait are idle, those that never said a '
      'word were never used, half a request is dropped, the rest is '
      'answered', () async {
    final port = await serve();
    final idle = [for (var n = 0; n < 3; n++) await _Client.connect(port)];
    for (final client in idle) {
      // Twice on the same connection.
      expect(await client.ask('/ping'), 200);
      expect(await client.ask('/ping'), 200);
    }
    final fresh = [for (var n = 0; n < 2; n++) await _Client.connect(port)];
    final half = await _Client.connect(port)
      ..send('GET /ping HTT');
    final used = await _Client.connect(port);
    expect(await used.ask('/ping'), 200);
    used.send('GET /ping HTTP/1.1\r\nHo');
    final busy = [
      for (var n = 0; n < 4; n++) (await _Client.connect(port))..get('/hold'),
    ];
    await _until(() => held.length == 4);
    await settled();
    final stopping = engine.stop();
    for (final hold in held) {
      hold.complete();
    }
    await stopping;
    expect(ends(), {
      'answered': 4,
      'idle_closed': 3,
      'never_used': 2,
      'dropped_unread': 2,
    });
    expect(engine.stopCensus!.open, 11);
    expect(engine.stopCensus!.accepted, 0);
    expect(await _statuses(busy), {200: 4});
    expect(await _statuses([...idle, ...fresh, half, used]), {null: 7});
  });

  test('one whose last request was refused before the stop is idle: it has its '
      'answer', () async {
    final port = await serve(maxInFlight: 1);
    final busy = (await _Client.connect(port))..get('/hold');
    await _until(() => held.length == 1);
    // One that dart:io never sees, and one that it reads.
    for (final path in ['/ping', '/pin%67']) {
      expect(await (await _Client.connect(port)).ask(path), 503);
    }
    await settled();
    final stopping = engine.stop();
    held.single.complete();
    await stopping;
    expect(ends(), {'answered': 1, 'idle_closed': 2});
    expect(await _statuses([busy]), {200: 1});
  });

  test('keep-alive clients that ask all along lose nothing, and the server '
      'says so', () async {
    final port = await serve();
    var going = true;
    final last = [
      for (var n = 0; n < 8; n++)
        () async {
          final client = await _Client.connect(port);
          int? status;
          var asked = 0;
          while (going) {
            status = await client.ask('/ping');
            asked++;
            if (client.isLast || status == null) {
              break;
            }
          }
          return (status: status, isLast: client.isLast, asked: asked);
        }(),
    ];
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await engine.stop();
    going = false;
    final all = await Future.wait(last);
    expect(all.map((one) => one.asked), everyElement(greaterThan(1)));
    // All were told by an answer that it was the last.
    expect(all.where((one) => one.status == 200 && one.isLast), hasLength(8));
    expect(ends(), {'answered': 8});
  });

  test('a connection made during the stop is one of those accepted', () async {
    final port = await serve(drainGrace: const Duration(milliseconds: 100));
    final hold = await _Client.connect(port)
      ..get('/hold');
    await _until(() => held.length == 1);
    // They lie in the queue of the system when the last call begins.
    final late = [for (var n = 0; n < 5; n++) _Client.connect(port)];
    final stopping = engine.stop();
    for (final client in await Future.wait(late)) {
      client.get('/ping');
      expect(await client.status(), 200);
    }
    held.single.complete();
    await stopping;
    expect(ends(), {'answered': 6});
    expect(await hold.status(), 200);
    expect(engine.stopCensus!.open! + engine.stopCensus!.accepted!, 6);
  });

  for (final late in [false, true]) {
    test('a forced stop${late ? ' in the middle of another' : ''} says how '
        'many handlers it cut off, and their end changes nothing', () async {
      final port = await serve(drainGrace: const Duration(seconds: 2));
      final idle = await _Client.connect(port);
      expect(await idle.ask('/ping'), 200);
      final fresh = await _Client.connect(port);
      final cut = [
        for (var n = 0; n < 3; n++) (await _Client.connect(port))..get('/hold'),
      ];
      await _until(() => held.length == 3);
      await settled();
      if (late) {
        unawaited(engine.stop());
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await engine.stop(force: true);
      final said = ends();
      expect(said, {
        'dropped_handling': 3,
        'idle_closed': 1,
        'dropped_unread': 1,
      });
      expect(await _statuses([...cut, idle, fresh]), {null: 5});
      for (final hold in held) {
        hold.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ends(), said);
    });
  }

  test('SHUTDOWN_TIMEOUT cuts off a handler and a client that does not read '
      'its answer: one in the handler, one in the write', () async {
    final port = await serve(
      shutdownTimeout: const Duration(milliseconds: 900),
    );
    final slow = await _Client.connect(port, reads: false)
      ..get('/large');
    final hung = await _Client.connect(port)
      ..get('/hold');
    // Closed long before the time is over.
    final fresh = await _Client.connect(port);
    await _until(() => held.length == 1 && engine.inFlight == 2);
    await settled();
    await engine.stop();
    expect(ends(), {'write_failed': 1, 'dropped_handling': 1, 'never_used': 1});
    expect(await fresh.lastWord(), isNull);
    expect(engine.stopCensus!.isTimedOut, isTrue);
    expect(await hung.status(), isNull);
    expect(await slow.received(), lessThan(64 << 20));
  });

  group('who connected and never sent anything', () {
    Future<List<_Client>> connect(int port) async {
      final clients = [for (var n = 0; n < 3; n++) await _Client.connect(port)];
      await settled();
      return clients;
    }

    test('was never used, and nobody is warned', () async {
      final clients = await connect(await serve());
      await engine.stop();
      expect(ends(), {'never_used': 3});
      expect(line().level, LogLevel.info);
      expect(engine.stopCensus!.lost, 0);
      expect(await _statuses(clients), {null: 3});
    });

    test('nor when it connects during the stop', () async {
      final port = await serve(drainGrace: const Duration(milliseconds: 300));
      final late = [for (var n = 0; n < 3; n++) _Client.connect(port)];
      final stopping = engine.stop();
      await Future.wait(late);
      await stopping;
      expect(ends(), {'never_used': 3});
    });

    test('nor when its idle timeout ends it during the stop, before the '
        'server looks', () async {
      await connect(
        await serve(
          idleTimeout: const Duration(milliseconds: 300),
          drainGrace: const Duration(milliseconds: 1500),
        ),
      );
      final stopping = engine.stop();
      await _until(() => engine.openConnections == 0);
      expect(engine.stopCensus, isNull);
      await stopping;
      expect(ends(), {'never_used': 3});
    });

    test('nor when the stop is forced after the server has looked', () async {
      final port = await serve();
      (await _Client.connect(port)).get('/hold');
      await _until(() => held.length == 1);
      await connect(port);
      unawaited(engine.stop());
      await _until(() => engine.openConnections == 1);
      await engine.stop(force: true);
      expect(ends(), {'never_used': 3, 'dropped_handling': 1});
    });

    test('is dropped unread when the time was over first', () async {
      await connect(
        await serve(
          shutdownTimeout: const Duration(milliseconds: 60),
          drainGrace: const Duration(seconds: 1),
        ),
      );
      await engine.stop();
      expect(ends(), {'dropped_unread': 3});
      expect(line().level, LogLevel.warning);
    });

    test('is dropped unread without a grace: nobody looked', () async {
      await connect(await serve(drainGrace: Duration.zero));
      await engine.stop();
      expect(ends(), {'dropped_unread': 3});
    });

    test('is dropped unread when handlers hold up every turn: what came '
        'meanwhile lies behind them', () async {
      await connect(await serve());
      // Longer than a turn may take there: a timer on Windows is up to 32 ms
      // late, and the server allows for that.
      final hold = Platform.isWindows ? 80 : 25;
      var isHolding = true;
      unawaited(() async {
        while (isHolding) {
          final watch = Stopwatch()..start();
          while (watch.elapsedMilliseconds < hold) {}
          await Future<void>.delayed(Duration.zero);
        }
      }());
      await engine.stop();
      isHolding = false;
      expect(ends(), {'dropped_unread': 3});
      expect(engine.stopCensus!.isTimedOut, isFalse);
    });
  });

  test('a client that reads its answer slowly, and in time, has it', () async {
    final port = await serve();
    final slow = await _Client.connect(port, reads: false)
      ..get('/large');
    await _until(() => engine.inFlight == 1);
    await settled();
    final stopping = engine.stop();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await slow.received(), greaterThan(64 << 20));
    await stopping;
    expect(ends(), {'answered': 1});
  });

  test('an answer whose source fails during the stop failed in the '
      'write', () async {
    final port = await serve();
    final client = await _Client.connect(port)
      ..get('/breaks');
    await _until(() => held.length == 1);
    final stopping = engine.stop();
    held.single.complete();
    await stopping;
    expect(ends(), {'write_failed': 1});
    expect(await client.received(), lessThan(1000));
  });

  test('WebSockets are upgraded ones, from before the stop and during '
      'it', () async {
    final port = await serve(drainGrace: const Duration(milliseconds: 300));
    final open = [
      for (var n = 0; n < 3; n++)
        await WebSocket.connect('ws://127.0.0.1:$port/ws'),
    ];
    final codes = [
      for (final socket in open)
        socket.listen(null).asFuture<void>().then((_) => socket.closeCode),
    ];
    final late = await _Client.connect(port)
      ..send('GET /ws HTTP/1.1\r\n');
    // One that closed before the stop is none of them.
    final gone = await WebSocket.connect('ws://127.0.0.1:$port/ws');
    await gone.close();
    await _until(() => engine.openWebSockets == 3);
    await _until(() => engine.openConnections == 4);
    final stopping = engine.stop();
    late.send(_handshake);
    expect(await late.status(), 101);
    await stopping;
    expect(ends(), {'upgraded': 4});
    expect(engine.stopCensus!.open, 4);
    expect(await Future.wait(codes), everyElement(WebSocketStatus.goingAway));
  });

  test('a WebSocket that is there from before the stop to its end, and never '
      'answers the close', () async {
    final port = await serve(
      shutdownTimeout: const Duration(milliseconds: 600),
    );
    final client = await _Client.connect(port)
      ..send('GET /ws HTTP/1.1\r\n$_handshake');
    expect(await client.status(), 101);
    await _until(() => engine.openWebSockets == 1);
    await engine.stop();
    expect(ends(), {'upgraded': 1});
    expect(engine.stopCensus!.open, 1);
  });

  test('a stop at any moment of an upgrade: the connection is in one '
      'number', () async {
    final seen = <String>{};
    for (var turns = 0; turns < 24; turns++) {
      final port = await serve();
      final client = await _Client.connect(port);
      await settled();
      client.send('GET /ws HTTP/1.1\r\n$_handshake');
      for (var n = 0; n < turns ~/ 2; n++) {
        await Future<void>.delayed(Duration.zero);
      }
      if (turns.isOdd) {
        await Future<void>.microtask(() {});
      }
      await engine.stop();
      final said = ends();
      expect(engine.stopCensus!.open, 1, reason: '$turns: $said');
      seen.addAll(said.keys);
      expect(await client.status(), 101);
    }
    expect(seen, {'upgraded'});
  });

  for (final isTaken in [true, false]) {
    test(
      'an upgrade that fails is none, ${isTaken ? 'and one that took the '
                'socket sent no answer' : 'and has an answer'}',
      () async {
        addTearDown(() => ServerEngine.webSocketUpgradeOverride = null);
        ServerEngine.webSocketUpgradeOverride =
            (
              request, {
              compression = CompressionOptions.compressionDefault,
              maxPayloadLength,
            }) async {
              if (isTaken) {
                await request.response.detachSocket(writeHeaders: false);
              }
              throw const SocketException('no');
            };
        final port = await serve(drainGrace: const Duration(milliseconds: 300));
        final client = await _Client.connect(port);
        await settled();
        final stopping = engine.stop();
        client.send('GET /ws HTTP/1.1\r\n$_handshake');
        expect(await client.status(), isTaken ? null : 400);
        await stopping;
        expect(ends(), {if (isTaken) 'write_failed': 1 else 'answered': 1});
      },
    );
  }

  test('a handshake that is refused is an answered one', () async {
    final port = await serve(drainGrace: const Duration(milliseconds: 300));
    final client = await _Client.connect(port);
    await settled();
    final stopping = engine.stop();
    client.send(
      'GET /ws HTTP/1.1\r\n'
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n$_handshake',
    );
    expect(await client.status(), 400);
    await stopping;
    expect(ends(), {'answered': 1});
  });

  test('clients that go away between requests are gone; one that leaves its '
      'handler working is not lost by the server', () async {
    final port = await serve(drainGrace: const Duration(milliseconds: 400));
    final idle = await _Client.connect(port);
    expect(await idle.ask('/ping'), 200);
    final fresh = await _Client.connect(port);
    final half = await _Client.connect(port)
      ..send('GET /pi');
    final body = await _Client.connect(port)
      ..send('POST /ignores HTTP/1.1\r\nHost: x\r\nContent-Le');
    final noHttp = await _Client.connect(port);
    final working = await _Client.connect(port)
      ..get('/hold');
    await _until(() => held.length == 1);
    await settled();
    final stopping = engine.stop();
    for (final client in [idle, fresh, half, body, working]) {
      client.leave();
    }
    noHttp.send('\x01\x02\r\n\r\n');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    held.single.complete();
    await stopping;
    final said = ends();
    // The system took the answer, or knew already that nobody is there.
    expect(
      (said.remove('answered') ?? 0) == 1 ||
          (said.remove('write_failed') ?? 0) == 1,
      isTrue,
    );
    expect(said, {'gone': 5});
  });

  test('refusals count as such, with a body and without, and other early '
      'answers as answers', () async {
    final port = await serve(
      maxInFlight: 1,
      maxHeaderLineBytes: 1000,
      drainGrace: const Duration(milliseconds: 400),
    );
    final clients = [for (var n = 0; n < 6; n++) await _Client.connect(port)];
    final hold = await _Client.connect(port)
      ..get('/hold');
    await _until(() => held.length == 1);
    await settled();
    final stopping = engine.stop();
    // Before dart:io reads it, and after it did: the server looks into a HEAD.
    clients[0].get('/ping');
    clients[1].send('HEAD /ping HTTP/1.1\r\nHost: x\r\n\r\n');
    // Its body never comes.
    clients[2].send(
      'POST /ignores HTTP/1.1\r\nHost: x\r\nContent-Length: 900000\r\n\r\nab',
    );
    // Two hosts are malformed at any time.
    clients[3].send('GET /ping HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n');
    final early = [for (final client in clients.take(4)) await client.status()];
    expect(early, [503, 503, 503, 400]);
    held.single.complete();
    expect(await hold.status(), 200);
    // There is room now.
    clients[4].send(
      'GET /ping HTTP/1.1\r\nHost: x\r\nX-Long: ${'a' * 2000}\r\n\r\n',
    );
    clients[5].send(
      'POST /ignores HTTP/1.1\r\nHost: x\r\nContent-Length: 900000\r\n\r\nab',
    );
    expect(await clients[4].status(), 431);
    expect(await clients[5].status(), 200);
    await stopping;
    expect(ends(), {'refused': 3, 'answered': 4});
  });

  // It leaves on a socket of its own, for the rest of the body still comes.
  for (final size in [8, 32 << 20]) {
    test('a stop ends no sooner than the last answer is written, also one that '
        'did not wait for the body: $size bytes', () async {
      final port = await serve();
      final client = await _Client.connect(port)
        ..send(
          'POST /ignores/$size HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: 900000\r\n\r\nab',
        );
      await _until(() => held.length == 1);
      final stopping = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      held.single.complete();
      await stopping;
      expect(ends(), {'answered': 1});
      expect(await client.status(), 200);
    });
  }

  test('who is sent away from the line is refused, not answered', () async {
    final port = await serve(
      maxConcurrency: 1,
      maxQueueDelay: const Duration(milliseconds: 40),
      drainGrace: const Duration(milliseconds: 800),
    );
    final clients = [for (var n = 0; n < 200; n++) await _Client.connect(port)];
    await settled();
    final stopping = engine.stop();
    // More than one handler at a time can do: the line grows, the door
    // refuses, and then those go who have waited for too long.
    for (final (n, client) in clients.indexed) {
      client.get('/turn');
      if (n % 4 == 3) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }
    await stopping;
    final told = [for (final client in clients) await client.status()];
    expect(told, everyElement(isIn([200, 503])));
    final refused = told.where((status) => status == 503).length;
    expect(ends(), {'refused': refused, 'answered': 200 - refused});
  });

  test('a client that resets the connection in the middle of its answer: '
      'dart:io calls it written, the census does not', () async {
    final port = await serve();
    final client = await _Client.connect(port, reads: false)
      ..get('/large');
    await _until(() => engine.inFlight == 1);
    await settled();
    final stopping = engine.stop();
    client.reset();
    await stopping;
    expect(ends(), {'write_failed': 1});
  }, testOn: 'linux');

  test('requests sent at once: the end is that of the last one the server '
      'had begun', () async {
    final port = await serve();
    final client = await _Client.connect(port)
      ..send(
        'GET /ping HTTP/1.1\r\nHost: x\r\n\r\n'
        'GET /hold HTTP/1.1\r\nHost: x\r\n\r\n',
      );
    // dart:io had read the second ahead: nobody told whose it is.
    await _until(() => held.length == 1);
    final stopping = engine.stop();
    held.single.complete();
    await stopping;
    expect(ends(), {'answered': 1});
    expect(await client.statuses(), [200, 200]);
  });

  group('behind an answer that began before the stop, and could not say that '
      'it was the last', () {
    for (final (:more, :said, :what) in [
      (more: 0, said: '', what: 'nothing: it is answered'),
      (more: 1, said: '', what: 'a request that dart:io has read ahead'),
      (more: 3, said: '', what: 'requests that lie in the system as well'),
      (
        more: 1,
        said: 'Connection: close\r\n',
        what: 'a request of a client that said itself that it had no other',
      ),
    ]) {
      test(what, () async {
        final port = await serve();
        final client = await _Client.connect(port)
          ..send('GET /parts HTTP/1.1\r\nHost: x\r\n$said\r\n');
        await _until(() => held.length == 1);
        final stopping = engine.stop();
        for (var n = 0; n < more; n++) {
          client.get('/ping');
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        // Past the closing of the door, which takes 60 ms on Windows, and the
        // grace after it.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        held.single.complete();
        await stopping;
        expect(await client.statuses(), [200]);
        expect(client.isLast, said.isNotEmpty);
        expect(ends(), {
          more > 0 && said.isEmpty ? 'dropped_unread' : 'answered': 1,
        });
      });
    }
  });

  test('a request that lies in the system when the stop is forced is no idle '
      'connection', () async {
    final port = await serve();
    final clients = [for (var n = 0; n < 20; n++) await _Client.connect(port)];
    // With a write of its own that does not wait for a turn of the event loop.
    final raw = [
      for (var n = 0; n < 20; n++)
        await RawSocket.connect(InternetAddress.loopbackIPv4, port),
    ];
    final request = latin1.encode('GET /ping HTTP/1.1\r\nHost: x\r\n\r\n');
    final got = [for (final _ in raw) StringBuffer()];
    final gone = <Future<void>>[];
    for (final (n, socket) in raw.indexed) {
      addTearDown(socket.close);
      final over = Completer<void>();
      gone.add(over.future);
      socket.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            if (socket.read() case final bytes?) {
              got[n].write(latin1.decode(bytes));
            }
          } else if (event == RawSocketEvent.readClosed && !over.isCompleted) {
            over.complete();
          }
        },
        onError: (Object _) => over.isCompleted ? null : over.complete(),
        onDone: () => over.isCompleted ? null : over.complete(),
      );
      socket.write(request);
    }
    int answers(StringBuffer got) => 'HTTP/1.1 200'.allMatches('$got').length;
    for (final client in clients) {
      expect(await client.ask('/ping'), 200);
    }
    await _until(() => got.every((got) => answers(got) == 1));
    for (final socket in raw) {
      socket.write(request);
    }
    await engine.stop(force: true);
    await Future.wait(gone);
    final unheard = got.where(
      (got) => answers(got) < 2 && !'$got'.contains('connection: close'),
    );
    final said = ends();
    expect(engine.stopCensus!.lost, unheard.length, reason: '$said');
    expect(said['idle_closed'], 20);
  }, testOn: 'linux');

  test('a request as long as a read has none behind it', () async {
    final port = await serve();
    final client = await _Client.connect(port);
    const head = 'POST /reads HTTP/1.1\r\nHost: x\r\nContent-Length: ';
    // The number has five digits.
    final length = (64 << 10) - head.length - 9;
    client.send('$head$length\r\n\r\n${'b' * length}');
    expect(await client.status(), 200);
    await settled();
    await engine.stop();
    expect(ends(), {'idle_closed': 1});
  });

  test('answered before the stop, with work left to do: idle', () async {
    final port = await serve();
    final client = await _Client.connect(port);
    expect(await client.ask('/defers'), 200);
    await _until(() => held.length == 1);
    expect(engine.inFlight, 1);
    final stopping = engine.stop();
    await settled();
    held.single.complete();
    await stopping;
    expect(ends(), {'idle_closed': 1});
  });

  test('those that still wait to be handed on when the stop is forced are '
      'dropped there', () async {
    final listener = SlowToClose();
    await listener.boundBy(() => serve(shared: false));
    final clients = [for (var n = 0; n < 40; n++) _Waiting()];
    final stopping = engine.stop();
    clients.forEach(listener.connections.add);
    await _until(() => listener.isClosing);
    await settled();
    unawaited(engine.stop(force: true));
    listener.closed.complete();
    await stopping;
    expect(clients.where((one) => one.isDestroyed), hasLength(40));
    expect(ends(), {'dropped_waiting': 40});
    expect(engine.stopCensus!.accepted, 40);
  });

  test('a storm: the server counts as many answers and refusals as the '
      'clients got', () async {
    const count = 2500;
    final port = await serve(maxQueueDelay: const Duration(milliseconds: 300));
    final clients = await _storm(port, count);
    await engine.stop();
    final told = await clients();
    final said = ends();
    expect(
      {'answered': told[200] ?? 0, 'refused': told[503] ?? 0},
      {'answered': said['answered'] ?? 0, 'refused': said['refused'] ?? 0},
      reason: 'the clients: $told, the server: $said',
    );
    expect((told[200] ?? 0) + (told[503] ?? 0), count, reason: '$told');
    expect(said['refused'], isPositive);
    expect(line().level, LogLevel.info);
  }, testOn: 'linux');

  test('a storm that is too much for the time: who heard nothing is '
      'dropped', () async {
    const count = 1500;
    final port = await serve(
      // Not enough to take all of them in and to answer them.
      shutdownTimeout: const Duration(milliseconds: 60),
    );
    final clients = await _storm(port, count);
    await engine.stop();
    final told = await clients();
    final census = engine.stopCensus!;
    final json = census.toJson();
    final heard = (told[200] ?? 0) + (told[503] ?? 0);
    expect(census.answered! + census.refused!, heard, reason: '$told, $json');
    expect(
      census.open! + census.accepted! - heard,
      census.lost,
      reason: '$told, $json',
    );
  }, testOn: 'linux');

  test('a WebSocket that dart:io had read ahead is an upgraded one, also when '
      'its client leaves during the stop', () async {
    for (final leaves in [false, true]) {
      final port = await serve(drainGrace: const Duration(milliseconds: 300));
      final client = await _Client.connect(port)
        ..send(
          'GET /parts HTTP/1.1\r\nHost: x\r\n\r\nGET /ws HTTP/1.1\r\n$_handshake',
        );
      await _until(() => held.length == 1);
      held.removeLast().complete();
      await _until(() => engine.openWebSockets == 1);
      final stopping = engine.stop();
      if (leaves) {
        client.leave();
      }
      await stopping;
      expect(ends(), {'upgraded': 1});
    }
  });

  test('a WebSocket read ahead and upgraded during the stop', () async {
    final port = await serve(drainGrace: const Duration(milliseconds: 300));
    final client = await _Client.connect(port)
      ..send(
        'GET /parts HTTP/1.1\r\nHost: x\r\n\r\nGET /ws HTTP/1.1\r\n$_handshake',
      );
    await _until(() => held.length == 1);
    final stopping = engine.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    held.removeLast().complete();
    await stopping;
    expect(ends(), {'upgraded': 1});
    expect(await client.statuses(), [200, 101]);
  });

  for (final isForced in [true, false]) {
    test('a stream between two parts of its body that '
        '${isForced ? 'a forced stop' : 'SHUTDOWN_TIMEOUT'} cuts off failed in '
        'the write', () async {
      final port = await serve(
        shutdownTimeout: const Duration(milliseconds: 500),
      );
      final client = await _Client.connect(port)
        ..get('/parts');
      expect(await client.status(), 200);
      await settled();
      await engine.stop(force: isForced);
      expect(ends(), {'write_failed': 1});
      held.single.complete();
    });
  }

  test('an answer to a body nobody reads, of a client that takes none of it, '
      'failed when it is given up', () async {
    final port = await serve(shutdownTimeout: const Duration(seconds: 8));
    // Holds the stop until the server has given up.
    (await _Client.connect(port)).get('/hold');
    await _until(() => held.length == 1);
    final client = await _Client.connect(port, reads: false);
    await settled();
    final stopping = engine.stop();
    client.send(
      'POST /large HTTP/1.1\r\nHost: x\r\nContent-Length: 900000\r\n\r\nab',
    );
    await _until(() => engine.openConnections == 1);
    await settled();
    held.single.complete();
    await stopping;
    expect(ends(), {'answered': 1, 'write_failed': 1});
  });

  for (final isRefused in [false, true]) {
    test(
      'a client that ends its side at once, and is ${isRefused ? 'refused' : 'answered within its body'}, '
      'has it, and the server says so',
      () async {
        final port = await serve(maxInFlight: isRefused ? 1 : null);
        final hold = await _Client.connect(port)
          ..get('/hold');
        final clients = [
          for (var n = 0; n < 40; n++) await _Client.connect(port),
        ];
        await _until(() => held.length == 1);
        await settled();
        final stopping = engine.stop();
        for (final (n, client) in clients.indexed) {
          client.send(
            isRefused
                ? 'GET /ping HTTP/1.1\r\nHost: x\r\n\r\n'
                : 'POST /ignores HTTP/1.1\r\nHost: x\r\n'
                      'Content-Length: 900000\r\n\r\nab',
          );
          if (n.isOdd) {
            await Future<void>.delayed(Duration(microseconds: 100 * n));
          }
          client.halfClose();
        }
        expect(await _statuses(clients), {isRefused ? 503 : 200: 40});
        held.single.complete();
        expect(await hold.status(), 200);
        await stopping;
        expect(
          ends(),
          isRefused ? {'refused': 40, 'answered': 1} : {'answered': 41},
        );
      },
    );
  }

  test('no connection stays in the list, whatever ended it', () async {
    final port = await serve(maxInFlight: 2);
    final idle = await _Client.connect(port);
    expect(await idle.ask('/ping'), 200);
    final left = await _Client.connect(port)
      ..send('GET /pi');
    final last = await _Client.connect(port)
      ..send('GET /ping HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    expect(await last.status(), 200);
    final unread = await _Client.connect(port)
      ..send(
        'POST /ignores HTTP/1.1\r\nHost: x\r\nContent-Length: 900000\r\n\r\n',
      );
    expect(await unread.status(), 200);
    final slow = await _Client.connect(port, reads: false)
      ..get('/large');
    await _until(() => engine.inFlight == 1);
    expect(engine.openConnections, greaterThanOrEqualTo(3));
    for (final client in [idle, left, unread, slow]) {
      client.leave();
    }
    await _until(() => engine.openConnections == 0);
  });
}

const String _handshake =
    'Host: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
    'Sec-WebSocket-Version: 13\r\n\r\n';

Future<void> _until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail('it did not come to that');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// How many of [clients] ended with which status; `null` for no answer.
Future<Map<int?, int>> _statuses(List<_Client> clients) async {
  final told = <int?, int>{};
  for (final client in clients) {
    final status = await client.lastWord();
    told[status] = (told[status] ?? 0) + 1;
  }
  return told;
}

/// A connection that the test writes to and reads from as it likes.
final class _Client {
  _Client._(this._socket, {required bool reads}) {
    _reading = _socket.listen(
      (bytes) {
        _length += bytes.length;
        if (_got.length < 1 << 16) {
          _got.write(latin1.decode(bytes));
        }
        _heard();
      },
      onError: (Object _) => _end(),
      onDone: _end,
    );
    if (!reads) {
      _reading.pause();
    }
    _socket.done.ignore();
  }

  static Future<_Client> connect(int port, {bool reads = true}) async {
    // Closed by the tear-down.
    // ignore: close_sinks
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    return _Client._(socket, reads: reads);
  }

  final Socket _socket;
  late final StreamSubscription<Uint8List> _reading;
  final StringBuffer _got = StringBuffer();
  int _length = 0;
  int _asked = 0;
  bool _isEnded = false;
  Completer<void>? _news;

  void _heard() {
    _news?.complete();
    _news = null;
  }

  void _end() {
    _isEnded = true;
    _heard();
  }

  void send(String text) => _socket.write(text);

  void get(String path) {
    _asked++;
    send('GET $path HTTP/1.1\r\nHost: x\r\n\r\n');
  }

  void leave() => _socket.destroy();

  /// Sends no more, and reads on.
  void halfClose() => _socket.close().ignore();

  /// Closes it with a reset, on Linux: `SO_LINGER` of no time.
  void reset() =>
      (_socket..setRawOption(
            RawSocketOption(
              1,
              13,
              Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
            ),
          ))
          .destroy();

  /// Whether an answer said that it was the last.
  bool get isLast => '$_got'.toLowerCase().contains('connection: close');

  List<int> _all() => [
    for (final match in RegExp(r'HTTP/1\.1 (\d{3})').allMatches('$_got'))
      int.parse(match[1]!),
  ];

  /// The status of the first answer, or `null` when there will be none.
  Future<int?> status() => _nth(1);

  Future<int?> _nth(int n) async {
    while (_all().length < n && !_isEnded) {
      await (_news ??= Completer<void>()).future.timeout(
        const Duration(seconds: 20),
      );
    }
    final all = _all();
    return all.length < n ? null : all[n - 1];
  }

  /// Asks for [path] and gives the status of its answer.
  Future<int?> ask(String path) {
    get(path);
    return _nth(_asked);
  }

  /// The answer to what was sent last, once the connection has ended.
  Future<int?> lastWord() async {
    await received();
    return isLast ? _all().lastOrNull : null;
  }

  Future<List<int>> statuses() async {
    await received();
    return _all();
  }

  /// How many bytes came, once the connection has ended.
  Future<int> received() async {
    if (_reading.isPaused) {
      _reading.resume();
    }
    while (!_isEnded) {
      await (_news ??= Completer<void>()).future.timeout(
        const Duration(seconds: 20),
      );
    }
    return _length;
  }
}

/// [count] clients in an isolate of their own, which have connected and sent
/// their request when this completes, while the server had no turn; then what
/// completes with how many got which status (0: none).
Future<Future<Map<int, int>> Function()> _storm(int port, int count) async {
  final directory = Directory.systemTemp.createTempSync('daravel_census');
  addTearDown(() => directory.deleteSync(recursive: true));
  final sent = File('${directory.path}/sent');
  final port0 = ReceivePort();
  final isolate = await Isolate.spawn(_stormers, (
    to: port0.sendPort,
    port: port,
    count: count,
    sent: sent.path,
  ), paused: true);
  addTearDown(() {
    isolate.kill(priority: Isolate.immediate);
    port0.close();
  });
  final told = port0.first.then((said) => said as Map<int, int>);
  isolate.resume(isolate.pauseCapability!);
  final watch = Stopwatch()..start();
  while (!sent.existsSync()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail('not all of $count have sent their request');
    }
    sleep(const Duration(milliseconds: 5));
  }
  return () => told;
}

Future<void> _stormers(
  ({SendPort to, int port, int count, String sent}) ask,
) async {
  final sockets = await Future.wait([
    for (var n = 0; n < ask.count; n++) Socket.connect('127.0.0.1', ask.port),
  ]);
  for (final socket in sockets) {
    socket.done.ignore();
    socket.write('GET /busy HTTP/1.1\r\nHost: x\r\n\r\n');
  }
  await Future.wait([for (final socket in sockets) socket.flush()]);
  File(ask.sent).createSync();
  Future<int> answer(Socket socket) async {
    final got = StringBuffer();
    try {
      await latin1.decoder
          .bind(socket)
          .forEach(got.write)
          .timeout(const Duration(seconds: 20));
    } on Object {
      // Reset: what came before counts.
    } finally {
      socket.destroy();
    }
    final match = RegExp(r'^HTTP/1\.1 (\d{3})').firstMatch('$got');
    return match == null ? 0 : int.parse(match[1]!);
  }

  final told = <int, int>{};
  for (final status in await Future.wait(sockets.map(answer))) {
    told[status] = (told[status] ?? 0) + 1;
  }
  ask.to.send(told);
}

/// A connection nobody has listened to yet.
final class _Waiting extends Stream<Uint8List> implements Socket {
  bool isDestroyed = false;

  @override
  void destroy() => isDestroyed = true;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get remotePort => 4243;

  @override
  int get port => 4242;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
