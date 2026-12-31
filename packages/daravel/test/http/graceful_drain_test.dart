import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show max;
import 'dart:typed_data';

// dart:io's HttpException is the one the client throws; the framework's
// (an HTTP error response) would shadow it.
import 'package:daravel/daravel.dart' hide HttpException;
import 'package:daravel/src/http/graceful_server_socket.dart';
import 'package:test/test.dart';

import 'support/engine.dart';
import 'support/slow_to_close.dart';
import 'support/websocket_counts.dart';

/// Opens a connection, waits for [send], then sends one request and
/// returns the whole response, or `closed` / the error.
Future<String> requestWhen(
  int port,
  Future<void> send, {
  String path = '/',
  void Function()? onSent,
}) async {
  Socket? socket;
  try {
    socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    await send;
    socket.write('GET $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
    await socket.flush();
    onSent?.call();
    final response = await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 10));
    return response.isEmpty ? 'closed' : response;
  } on Object catch (error) {
    return 'error: $error';
  } finally {
    socket?.destroy();
  }
}

/// Waits until [done] (a connection reaches the isolate a moment after
/// the client's connect returns, longer on a loaded machine).
Future<void> until(FutureOr<bool> Function() done, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!await done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// What a keep-alive client's failed request means for the drain.
enum DrainOutcome {
  /// A new connection the server no longer took: allowed, the client goes
  /// to another server.
  refusedNew,

  /// A request sent on a connection the server closed under it: what the
  /// drain must never do.
  closedOnRequest,

  /// A response that started and did not end.
  cutShort,
}

/// Classifies [error], thrown while [connecting] (in `getUrl`, before the
/// request is written) or later (sending it, reading the response).
///
/// A [SocketException] or a raw [OSError] counts as refused only while
/// connecting: `HttpClient` sets `tcpNoDelay` on a new socket inside `getUrl`,
/// and on a socket the server reset that throws an [OSError], not a
/// [SocketException] (seen on macOS). Later, either means a request was lost,
/// so it is not excused. Anything else is not a drain outcome: `null`, rethrow
/// it.
DrainOutcome? classifyDrainError(Object error, {required bool connecting}) =>
    switch (error) {
      SocketException() || OSError() when connecting => DrainOutcome.refusedNew,
      SocketException() || OSError() => DrainOutcome.cutShort,
      HttpException(:final message)
          when message.contains('before full header') =>
        DrainOutcome.closedOnRequest,
      HttpException() => DrainOutcome.cutShort,
      _ => null,
    };

/// The other isolate of a shared port: answers `other`, and its accepted
/// count to each message on the port it sends first.
Future<void> otherIsolate(List<Object> args) async {
  final socket = await GracefulServerSocket.bind(
    InternetAddress.loopbackIPv4,
    args[0] as int,
    shared: true,
  );
  HttpServer.listenOn(socket).listen(
    (r) => r.response
      ..write('other')
      ..close(),
  );
  final control = ReceivePort();
  control.listen((Object? reply) => (reply! as SendPort).send(socket.accepted));
  (args[1] as SendPort).send(control.sendPort);
}

/// Sends [count] requests for [path], each on a connection of its own, and says
/// what came back. Once all are sent it makes the file [sent].
Future<void> _ask(
  ({SendPort to, int port, String path, int count, String sent}) ask,
) async {
  var left = ask.count;
  // Whoever cannot connect says so too: an error would end the isolate, and
  // the test would wait for its answers for ever.
  Future<String> one() async {
    var isSent = false;
    void sent() {
      if (!isSent) {
        isSent = true;
        if (--left == 0) {
          File(ask.sent).createSync();
        }
      }
    }

    try {
      return await requestWhen(
        ask.port,
        Future<void>.value(),
        path: ask.path,
        onSent: sent,
      );
    } on Object catch (error) {
      return 'not connected: $error';
    } finally {
      sent(); // Or it never will be.
    }
  }

  ask.to.send(await Future.wait([for (var n = 0; n < ask.count; n++) one()]));
}

/// Asks for [path] [count] times from an isolate of its own while this one is
/// busy, as under load: it accepts nobody until all have sent their request,
/// however long that takes on this machine. Completes then, with what will
/// complete with the answers.
Future<Future<List<String>> Function()> _askedWhileBusy(
  int port,
  String path,
  int count,
) async {
  final directory = Directory.systemTemp.createTempSync('daravel_drain');
  addTearDown(() => directory.deleteSync(recursive: true));
  final sent = File('${directory.path}/sent');
  final ports = ReceivePort();
  // Paused, so that this isolate is busy before the first connects: a request
  // it takes before starts the measuring of its lag.
  final clients = await Isolate.spawn(_ask, (
    to: ports.sendPort,
    port: port,
    path: path,
    count: count,
    sent: sent.path,
  ), paused: true);
  addTearDown(() {
    clients.kill(priority: Isolate.immediate);
    ports.close();
  });
  final answers = ports.first.then((said) => said as List<String>);
  clients.resume(clients.pauseCapability!);
  final watch = Stopwatch()..start();
  while (!sent.existsSync()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      fail('not all of $count have sent their request');
    }
    sleep(const Duration(milliseconds: 5));
  }
  return () => answers;
}

/// A connection whose request has arrived, and is read once it is [report]ed.
final class _Arrived extends Stream<Uint8List> implements Socket {
  _Arrived([this._path = '/ping', this._toAnswer = Duration.zero]);

  final String _path;

  /// How long the event loop is held up by an answer.
  final Duration _toAnswer;
  final StreamController<Uint8List> _request = StreamController<Uint8List>();
  final BytesBuilder _answer = BytesBuilder();
  final Completer<void> _done = Completer<void>();

  String get answer => latin1.decode(_answer.toBytes());

  bool _isReported = false;

  /// Whether the server listens to it.
  bool get isHandedOn => _request.hasListener;

  void report() {
    if (!_done.isCompleted && !_isReported) {
      _isReported = true;
      _request.add(latin1.encode('GET $_path HTTP/1.1\r\nHost: x\r\n\r\n'));
    }
  }

  /// The first line of its request is read, and the rest is on its way.
  void reportHalf() => _request.add(latin1.encode('GET $_path HTTP/1.1\r\n'));

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _request.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(List<int> data) {
    sleep(_toAnswer);
    _answer.add(data);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async => destroy();

  @override
  void destroy() {
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get port => 4242;

  @override
  int get remotePort => 4243;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// How far the event loop of this isolate gets behind, from now on.
final class _Lag {
  _Lag() {
    _timer = Timer.periodic(_tick, (_) => _look());
  }

  static const Duration _tick = Duration(milliseconds: 10);
  final Stopwatch _since = Stopwatch()..start();
  late final Timer _timer;
  Duration _most = Duration.zero;

  void _look() {
    final late = _since.elapsed - _tick;
    _since.reset();
    if (late > _most) {
      _most = late;
    }
  }

  /// The most it was.
  Duration stop() {
    _timer.cancel();
    _look();
    return _most;
  }
}

/// How many were told what: the first line of each answer, or the error.
Map<String, int> _told(List<String> answers) {
  final told = <String, int>{};
  for (final answer in answers) {
    // A client's own port is in the text of its error.
    final line = answer
        .split('\r\n')
        .first
        .replaceAll(RegExp(r'port = \d+'), 'port');
    told[line] = (told[line] ?? 0) + 1;
  }
  return told;
}

/// How many connect before the server accepts any: no more than the queue of
/// the system holds, [most] where that is 4096 as on Linux. macOS takes 128
/// (`kern.ipc.somaxconn`) and drops who comes then, whose next try, a second
/// later, finds the port closed. Windows shortens the queue without a word and
/// refuses the others, who try again for two seconds.
int waiting(int most) {
  final queue = File('/proc/sys/net/core/somaxconn');
  final holds = queue.existsSync() ? int.parse(queue.readAsStringSync()) : 128;
  return holds >= most ? most : 120;
}

/// How long `/busy` works for each request.
Duration busyFor = const Duration(milliseconds: 5);

/// What `/behind` calls when it has held the event loop up.
void Function()? onBehind;

/// What `/held` waits for.
Future<void> Function()? onHeld;

Application drainApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) => router
            ..get('/ping', (_) => 'pong')
            // Half a second for a hundred of them, whatever else waits.
            ..get('/busy', (_) {
              // Worked and not slept: on Windows a sleep of 5 ms takes 16.
              final watch = Stopwatch()..start();
              while (watch.elapsed < busyFor) {}
              return 'busy';
            })
            ..get('/behind', (_) {
              sleep(const Duration(milliseconds: 200));
              onBehind?.call();
              return 'behind';
            })
            ..get('/slow', (_) async {
              await Future<void>.delayed(const Duration(milliseconds: 800));
              return 'slow';
            })
            ..get('/held', (_) async {
              await onHeld!();
              return 'held';
            })
            ..ws('/ws', (socket, _) => socket.add('hello'))
            // Its headers go out at once, its body over half a second.
            ..get(
              '/stream',
              (_) => Response.stream(
                Stream<List<int>>.periodic(
                  const Duration(milliseconds: 50),
                  (i) => utf8.encode('chunk $i\n'),
                ).take(10),
                contentType: 'text/plain',
              ),
            ),
        )
        .create();

void main() {
  // First, so it runs last: after every tear-down of the tests.
  tearDown(expectWebSocketCountsReleased);

  group('dart:io: what the drain relies on (each OS in CI)', () {
    test('HttpServer.close closes a connection accepted before it whose '
        'request had not arrived (why the engine needs the wrapper)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(
        (r) => r.response
          ..write('ok')
          ..close(),
      );
      final send = Completer<void>();
      final answer = requestWhen(server.port, send.future);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final closing = server.close();
      send.complete();
      expect(await answer, isNot(contains('200 OK')));
      await closing;
    });

    test('with GracefulServerSocket a connection accepted before '
        'stopAccepting is answered, a new one refused', () async {
      final socket = await GracefulServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final server = HttpServer.listenOn(socket);
      server.listen(
        (r) => r.response
          ..write('ok')
          ..close(),
      );
      final send = Completer<void>();
      final answer = requestWhen(socket.port, send.future);
      await until(() => socket.accepted == 1, 'the connection accepted');
      await socket.stopAccepting();
      await socket.stopAccepting(); // idempotent
      expect(socket.accepting, isFalse);
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, socket.port),
        throwsA(isA<SocketException>()),
      );
      send.complete();
      expect(await answer, contains('200 OK'));
      await socket.finish();
      await socket.finish(); // idempotent
      await server.close().timeout(const Duration(seconds: 5));
    });

    test('shared port, two isolates: all connections accepted before one '
        'stops accepting are answered; new ones go to the other', () async {
      final socket = await GracefulServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: true,
      );
      final server = HttpServer.listenOn(socket);
      server.listen(
        (r) => r.response
          ..write('main')
          ..close(),
      );
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(otherIsolate, [
        socket.port,
        ready.sendPort,
      ]);
      addTearDown(() => isolate.kill(priority: Isolate.immediate));
      final other = await ready.first as SendPort;
      Future<int> otherAccepted() async {
        final reply = ReceivePort();
        other.send(reply.sendPort);
        final count = await reply.first as int;
        reply.close();
        return count;
      }

      final send = Completer<void>();
      final before = [
        for (var i = 0; i < 20; i++) requestWhen(socket.port, send.future),
      ];
      await until(
        () async => socket.accepted + await otherAccepted() == 20,
        'the 20 connections accepted',
      );
      await socket.stopAccepting();
      final after = [
        for (var i = 0; i < 10; i++)
          await requestWhen(socket.port, Future<void>.value()),
      ];
      send.complete();
      final answers = await Future.wait(before);
      expect(answers.where((a) => !a.contains('200 OK')), isEmpty);
      expect(after.where((a) => !a.contains('200 OK')), isEmpty);
      expect(after.where((a) => a.contains('main')), isEmpty);
      await socket.finish();
      await server.close();
    });

    test('a bind that fails leaks nothing', () async {
      final taken = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(taken.close);
      await expectLater(
        GracefulServerSocket.bind(InternetAddress.loopbackIPv4, taken.port),
        throwsA(isA<SocketException>()),
      );
    });
  });

  group('ServerEngine.stop', () {
    Future<(Application, ServerEngine)> serving({
      Duration drainGrace = const Duration(milliseconds: 250),
      Duration drainDelay = Duration.zero,
      Duration shutdownTimeout = const Duration(seconds: 5),
      int? maxInFlight,
      Duration? maxQueueDelay,
      Logger? logger,
      bool shared = true,
    }) async {
      final app = drainApp();
      await app.boot();
      addTearDown(app.shutdown);
      final engine = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          shutdownTimeout: shutdownTimeout,
          drainGrace: drainGrace,
          drainDelay: drainDelay,
          maxInFlight: maxInFlight,
          maxQueueDelay: maxQueueDelay,
          shared: shared,
        ),
        kernel: app.kernel,
        logger: logger ?? Logger(minimumLevel: LogLevel.critical),
      );
      await engine.start();
      return (app, engine);
    }

    test('with a drain delay, a connection made after the stop began is '
        'answered, readiness failing, until the port closes', () async {
      final (_, engine) = await serving(
        drainDelay: const Duration(milliseconds: 800),
      );
      final port = engine.port!;
      final watch = Stopwatch()..start();
      final stopping = engine.stop();
      // Made after the stop: a proxy that has not seen the 503 yet.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final late = await requestWhen(port, Future.value(), path: '/ping');
      expect(late, contains('200 OK'));
      expect(late.toLowerCase(), contains('connection: close'));
      final ready = await requestWhen(port, Future.value(), path: '/up/ready');
      expect(ready, contains('503'));
      await stopping;
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 800)),
      );
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, port),
        throwsA(isA<SocketException>()),
      );
    });

    test('a drain delay takes at most half the shutdown timeout, with a '
        'warning at the start: the rest is for the requests', () async {
      final log = MemoryHandler();
      final (_, engine) = await serving(
        drainDelay: const Duration(seconds: 30),
        drainGrace: Duration.zero,
        shutdownTimeout: const Duration(seconds: 3),
        logger: Logger(handlers: [log]),
      );
      expect(
        log.matching(LogLevel.warning, 'SHUTDOWN_DRAIN_DELAY').single.message,
        contains('a stop waits 1500 ms'),
      );
      final port = engine.port!;
      // For a request that asks for it as well the stop ends once the port is
      // closed: that is waited for, and not guessed with a time. Then the
      // request takes some of the rest.
      final closed = Completer<void>();
      onHeld = () async {
        await engine.stop();
        closed.complete();
        await Future<void>.delayed(const Duration(milliseconds: 300));
      };
      addTearDown(() => onHeld = null);
      final watch = Stopwatch()..start();
      final stopping = engine.stop();
      // Accepted in the delay.
      final late = requestWhen(port, Future.value(), path: '/held');
      await Future.any([closed.future, late]);
      await expectLater(
        Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          // Windows tries a closed port for two seconds.
          timeout: const Duration(milliseconds: 200),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(await late, contains('200 OK'));
      await stopping;
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('SHUTDOWN_DRAIN_DELAY sets the delay; none by default', () {
      expect(ServeOptions.fromEnv(Env.fromMap({})).drainDelay, Duration.zero);
      expect(
        ServeOptions.fromEnv(Env.fromMap({'SHUTDOWN_DRAIN_DELAY': '1500ms'}))
            .drainDelay,
        const Duration(milliseconds: 1500),
      );
    });

    test('a drain delay longer than the shutdown timeout ends within it, and '
        'a forced stop ends it at once', () async {
      final (_, engine) = await serving(
        drainDelay: const Duration(seconds: 30),
        // The grace after it, too, stays within the timeout.
        drainGrace: const Duration(seconds: 2),
        shutdownTimeout: const Duration(seconds: 1),
      );
      final watch = Stopwatch()..start();
      await engine.stop();
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1800)));
      final (_, other) = await serving(
        drainDelay: const Duration(seconds: 30),
        shutdownTimeout: const Duration(seconds: 30),
      );
      watch.reset();
      final stopping = other.stop();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await other.stop(force: true);
      await stopping;
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    });

    test('connections accepted before the drain are answered, with '
        'Connection: close, and stop ends within its timeout', () async {
      if (dartIoOnly(
            'the test counts connections by acceptedConnections, which only dart:io counts',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving();
      final port = engine.port!;
      final send = Completer<void>();
      final pending = [
        for (var i = 0; i < 20; i++)
          requestWhen(port, send.future, path: '/ping'),
      ];
      await until(
        () => engine.acceptedConnections == 20,
        'the 20 connections accepted',
      );
      final watch = Stopwatch()..start();
      final stopping = engine.stop();
      send.complete();
      final answers = await Future.wait(pending);
      await stopping;
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(answers.where((a) => !a.contains('200 OK')), isEmpty);
      expect(
        answers.every((a) => a.toLowerCase().contains('connection: close')),
        isTrue,
      );
    });

    test('connections that wait in the kernel when it stops are answered as '
        'well, with Connection: close', () async {
      final (_, engine) = await serving(
        shutdownTimeout: const Duration(seconds: 20),
      );
      final asked = await _askedWhileBusy(engine.port!, '/ping', waiting(400));
      final stopping = engine.stop();
      final answers = await asked();
      await stopping;
      expect(_told(answers), {'HTTP/1.1 200 OK': waiting(400)});
      expect(
        answers.every((a) => a.toLowerCase().contains('connection: close')),
        isTrue,
      );
    });

    test('a stop in a storm answers who has connected, thousands of them: '
        'those it cannot serve in time with 503, and the connection '
        'closes', () async {
      if (dartIoOnly('the native engines take them in at once')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving(
        maxQueueDelay: const Duration(milliseconds: 300),
      );
      final asked = await _askedWhileBusy(engine.port!, '/busy', 2500);
      final watch = Stopwatch()..start();
      await engine.stop();
      expect(watch.elapsedMilliseconds, lessThan(5500));
      final answers = await asked();
      final served = answers.where((a) => a.startsWith('HTTP/1.1 200'));
      final refused = answers.where((a) => a.startsWith('HTTP/1.1 503'));
      // How many are served is for the machine to say, and nobody is an answer
      // too; that everyone hears one or the other holds on any.
      expect(served.length + refused.length, 2500, reason: '${_told(answers)}');
      expect(refused, isNotEmpty);
      for (final answer in answers) {
        expect(answer.toLowerCase(), contains('connection: close'));
      }
      for (final answer in refused) {
        expect(answer.toLowerCase(), contains('retry-after: '));
      }
    }, testOn: 'linux');

    test('a burst that had connected is served whole when there is time, '
        'though that takes longer than HTTP_MAX_QUEUE_DELAY', () async {
      if (dartIoOnly('the native engines take them in at once')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      // Less than all of them take, and six times what the sixteen take that
      // are served in one turn.
      const limit = Duration(milliseconds: 500);
      final (_, engine) = await serving(
        maxQueueDelay: limit,
        shutdownTimeout: const Duration(seconds: 20),
      );
      final asked = await _askedWhileBusy(engine.port!, '/busy', waiting(200));
      final lag = _Lag();
      // A second of work, or 600 ms.
      await engine.stop();
      final answers = await asked();
      final behind = lag.stop();
      final told = _told(answers);
      final reason =
          '${engine.shedRequests} were refused, the event loop was up to '
          '${behind.inMilliseconds} ms behind';
      // Where the machine takes longer than the limit for one turn, some are
      // refused for that, as at any other time; but nobody is lost.
      if (behind > limit) {
        told['HTTP/1.1 200 OK'] =
            (told['HTTP/1.1 200 OK'] ?? 0) +
            (told.remove('HTTP/1.1 503 Service Unavailable') ?? 0);
      }
      expect(told, {'HTTP/1.1 200 OK': waiting(200)}, reason: reason);
    });

    test(
      'a request that had arrived is answered though it is read after the '
      'drain grace: a machine that is late reports a few at a time',
      () async {
        if (dartIoOnly('of how dart:io reports what arrived') case final why?) {
          markTestSkipped(why);
          return;
        }
        final listener = SlowToClose()..closed.complete();
        final (_, engine) = await listener.boundBy(
          () => serving(
            drainGrace: const Duration(milliseconds: 2),
            shared: false, // One listener.
          ),
        );
        final clients = [for (var n = 0; n < 320; n++) _Arrived()];
        clients.forEach(listener.connections.add);
        // As the event handler of dart:io: 16 of those that wait at a time.
        var reported = 0;
        final reports = Timer.periodic(const Duration(milliseconds: 1), (
          timer,
        ) {
          if (!clients.last.isHandedOn) {
            return;
          }
          for (final client in clients.skip(reported).take(16)) {
            client.report();
          }
          reported += 16;
        });
        addTearDown(reports.cancel);
        await engine.stop();
        final served = clients.where(
          (one) => one.answer.startsWith('HTTP/1.1 200'),
        );
        expect(served, hasLength(clients.length));
      },
    );

    test('a stop that falls behind serves nobody more, also when the event '
        'loop has caught up', () async {
      if (dartIoOnly('of the line that GracefulServerSocket keeps')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final listener = SlowToClose()..closed.complete();
      final (_, engine) = await listener.boundBy(
        () => serving(
          maxQueueDelay: const Duration(milliseconds: 60),
          shared: false, // One listener.
        ),
      );
      // The first holds the event loop up for longer than that, whatever else
      // the machine does.
      final clients = [
        for (var n = 0; n < 320; n++) _Arrived(n == 0 ? '/behind' : '/ping'),
      ];
      clients.forEach(listener.connections.add);
      // The second has come meanwhile. The others do one at a time, when the
      // event loop is not behind any more.
      onBehind = () => clients[1].report();
      addTearDown(() => onBehind = null);
      var next = 0;
      final reports = Timer.periodic(const Duration(milliseconds: 1), (_) {
        if (next < 2 && !clients[1].isHandedOn ||
            next == 1 && clients[1].answer.isEmpty) {
          return;
        }
        if (next < clients.length && clients[next].isHandedOn) {
          clients[next++].report();
        }
      });
      addTearDown(reports.cancel);
      await engine.stop();
      expect(clients.first.answer, startsWith('HTTP/1.1 200'));
      expect(
        clients.skip(1).where((one) => !one.answer.startsWith('HTTP/1.1 503')),
        isEmpty,
      );
    });

    for (final (what, path) in [
      ('half a request', null),
      ('a health probe', '/up'),
    ]) {
      test('$what that is read while the event loop is behind for a moment '
          'refuses nobody: the next one is served', () async {
        if (dartIoOnly('of the line that GracefulServerSocket keeps')
            case final why?) {
          markTestSkipped(why);
          return;
        }
        final listener = SlowToClose()..closed.complete();
        final (_, engine) = await listener.boundBy(
          () => serving(
            // Half of what `/behind` takes, and twice what is left of that in
            // the average of the lag.
            maxQueueDelay: const Duration(milliseconds: 100),
            // So that it has sent its request by then, on any machine.
            drainGrace: const Duration(seconds: 1),
            shared: false, // One listener.
          ),
        );
        final early = _Arrived(path ?? '/ping');
        listener.connections.add(early);
        await until(() => early.isHandedOn, 'the early one handed on');
        final clients = [
          for (var n = 0; n < 40; n++) _Arrived(n == 0 ? '/behind' : '/ping'),
        ];
        clients.forEach(listener.connections.add);
        var wasBehind = false;
        onBehind = () {
          wasBehind = true;
          path == null ? early.reportHalf() : early.report();
        };
        addTearDown(() => onBehind = null);
        // The next one when the event loop has caught up, a few ticks of the
        // timer that measures it later. Only one: on a slow machine more of
        // them would put it behind again.
        var turns = 0;
        final reports = Timer.periodic(const Duration(milliseconds: 5), (_) {
          if (!clients.last.isHandedOn) {
            return;
          }
          if (!wasBehind) {
            clients.first.report();
          } else if (++turns == 5) {
            clients[1].report();
          }
        });
        addTearDown(reports.cancel);
        await engine.stop();
        // Not that it is refused.
        expect(early.answer, path == null ? '' : contains('"draining"'));
        expect(clients.first.answer, startsWith('HTTP/1.1 200'));
        expect(clients[1].answer, startsWith('HTTP/1.1 200'));
      });
    }

    for (final (which, before) in [
      ('taken in by its last call', false),
      ('handed on before it began', true),
    ]) {
      test('SHUTDOWN_TIMEOUT ends a stop also while the requests that arrived '
          'leave no turn to its timer: connections $which', () async {
        if (dartIoOnly('of how dart:io reports what arrived') case final why?) {
          markTestSkipped(why);
          return;
        }
        final listener = SlowToClose()..closed.complete();
        final (_, engine) = await listener.boundBy(
          () => serving(
            shutdownTimeout: const Duration(milliseconds: 600),
            shared: false, // One listener.
          ),
        );
        // Three seconds of answers at least.
        final clients = [
          for (var n = 0; n < 300; n++)
            _Arrived('/ping', const Duration(milliseconds: 10)),
        ];
        clients.forEach(listener.connections.add);
        if (before) {
          await until(() => clients.last.isHandedOn, 'the last handed on');
        }
        // Each in an event of its own, as dart:io does, and all of them before
        // the timer of the stop is due.
        final events = ReceivePort();
        addTearDown(events.close);
        events.listen((n) => clients[n as int].report());
        final reports = Timer.periodic(const Duration(milliseconds: 1), (
          timer,
        ) {
          if (clients.last.isHandedOn) {
            timer.cancel();
            for (var n = 0; n < clients.length; n++) {
              events.sendPort.send(n);
            }
          }
        });
        addTearDown(reports.cancel);
        final watch = Stopwatch()..start();
        await engine.stop();
        expect(watch.elapsedMilliseconds, lessThan(2000));
        final answered = clients.where((one) => one.answer.isNotEmpty);
        expect(answered, isNotEmpty);
        expect(answered.length, lessThan(clients.length));
        // The one that is being read when the time is over is the last.
        expect(
          clients.skip(answered.length + 1).any((one) => one.answer != ''),
          isFalse,
        );
      });
    }

    test('a refusal while it stops ends its connection: what the client sent '
        'behind it is not answered', () async {
      if (dartIoOnly('of the refusal before dart:io reads') case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving(maxInFlight: 1);
      final port = engine.port!;
      final slow = requestWhen(port, Future<void>.value(), path: '/slow');
      await until(() => engine.inFlight == 1, 'the slow request');
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(socket.destroy);
      final got = StringBuffer();
      final ended = utf8.decoder
          .bind(socket)
          .listen(got.write)
          .asFuture<void>();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final stopping = engine.stop();
      socket.write('GET /ping HTTP/1.1\r\nHost: x\r\n\r\n');
      await until(() => got.isNotEmpty, 'the refusal');
      socket.write('GET /ping HTTP/1.1\r\nHost: x\r\n\r\n');
      await ended.timeout(const Duration(seconds: 1)).catchError((Object _) {});
      expect('$got', startsWith('HTTP/1.1 503'));
      expect('$got'.toLowerCase(), contains('connection: close'));
      expect('HTTP/1.1'.allMatches('$got'), hasLength(1));
      expect(await slow, contains('200 OK'));
      await stopping;
    });

    test('one deadline covers those it takes in: SHUTDOWN_TIMEOUT', () async {
      if (dartIoOnly('the native engines take them in at once')
          case final why?) {
        markTestSkipped(why);
        return;
      }
      // What this machine needs now to take as many in and to answer them.
      final count = waiting(500);
      final (_, idle) = await serving();
      final pinged = await _askedWhileBusy(idle.port!, '/ping', count);
      final watch = Stopwatch()..start();
      final stopping = idle.stop();
      expect(_told(await pinged()), {'HTTP/1.1 200 OK': count});
      final needed = watch.elapsed;
      await stopping;
      // Time enough to refuse them all, and for two fifths of the work.
      final timeout = Duration(
        milliseconds: max(1000, 6 * needed.inMilliseconds),
      );
      busyFor = timeout * 2.5 ~/ count;
      addTearDown(() => busyFor = const Duration(milliseconds: 5));
      final (_, engine) = await serving(shutdownTimeout: timeout);
      final asked = await _askedWhileBusy(engine.port!, '/busy', count);
      watch.reset();
      await engine.stop();
      expect(watch.elapsedMilliseconds, lessThan(timeout.inMilliseconds + 500));
      final answers = await asked();
      // Whoever it had no time for heard so.
      expect(answers.where((a) => a.contains(' 503 ')), isNotEmpty);
      expect(
        answers.where((a) => !a.startsWith('HTTP/1.1 ')),
        isEmpty,
        reason: '${_told(answers)}, ${engine.shedRequests} were refused',
      );
    });

    test('a WebSocket handshake read during the drain is upgraded as well '
        'where any other request is refused for HTTP_MAX_IN_FLIGHT', () async {
      if (dartIoOnly('relic_native serves no WebSocket') case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving(maxInFlight: 1);
      final port = engine.port!;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final slow = client
          .getUrl(Uri.parse('http://127.0.0.1:$port/slow'))
          .then((request) => request.close());
      await until(() => engine.inFlight == 1, 'the slow request');
      Future<String> ask(String head) async {
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
        try {
          // Half of it, so the server has taken the connection.
          socket.write('GET /ws HTTP/1.1\r\n');
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 250));
          socket.write(head);
          final bytes = await socket
              .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk))
              .timeout(const Duration(seconds: 10));
          return latin1.decode(bytes);
        } finally {
          socket.destroy();
        }
      }

      final handshake = ask(
        'Host: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
        'Sec-WebSocket-Version: 13\r\n\r\n',
      );
      final other = ask('Host: x\r\n\r\n');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final stopping = engine.stop();
      expect(await handshake, startsWith('HTTP/1.1 101'));
      expect(await other, startsWith('HTTP/1.1 503'));
      expect((await slow).statusCode, 200);
      await stopping;
    });

    test('a WebSocket handshake read during the drain is upgraded and told '
        'to go away, not refused with 426', () async {
      if (dartIoOnly(
            'the test counts connections by acceptedConnections, which only dart:io counts',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving();
      final port = engine.port!;
      final send = Completer<void>();
      Future<String> handshake() async {
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
        try {
          await send.future;
          socket.write(
            'GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
            'Connection: Upgrade\r\n'
            'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
            'Sec-WebSocket-Version: 13\r\n\r\n',
          );
          await socket.flush();
          // Everything until the server closes: the 101, the frame it sent
          // and its close frame (goingAway, 1001).
          final bytes = await socket
              .fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk))
              .timeout(const Duration(seconds: 10));
          return latin1.decode(bytes);
        } on Object catch (error) {
          return 'error: $error';
        } finally {
          socket.destroy();
        }
      }

      final pending = [for (var i = 0; i < 5; i++) handshake()];
      await until(
        () => engine.acceptedConnections == 5,
        'the 5 connections accepted',
      );
      final stopping = engine.stop();
      send.complete();
      final answers = await Future.wait(pending);
      await stopping;
      for (final answer in answers) {
        expect(answer, startsWith('HTTP/1.1 101'), reason: answer);
        expect(answer, isNot(contains('426')));
        final frames = answer.substring(answer.indexOf('\r\n\r\n') + 4);
        expect(
          answer,
          contains('hello'),
          reason: 'after the headers: ${frames.codeUnits}',
        );
        // The close frame's status code, 1001 (goingAway), big-endian.
        expect(answer, contains(String.fromCharCodes(const [0x03, 0xE9])));
      }
    });

    test('a keep-alive client sending all along gets every answer: told to '
        'close, it opens its next connection elsewhere', () async {
      if (dartIoOnly(
            'relic_native keeps accepting during drainGrace, then closes a '
            'connection whose request it has not read yet',
          )
          case final why?) {
        markTestSkipped(why);
        return;
      }
      final (_, engine) = await serving();
      final port = engine.port!;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      // Three outcomes, counted apart: a request sent on a connection the
      // server closed under it (what the drain must never do), a response
      // cut short, and a new connection refused once the server stopped
      // accepting (allowed: the client goes to another server).
      final closedOnRequest = <String>[];
      final cutShort = <String>[];
      var refusedNew = 0;
      var answered = 0;
      var going = true;
      final load = () async {
        while (going) {
          var connecting = true;
          try {
            final request = await client.getUrl(
              Uri.parse('http://127.0.0.1:$port/ping'),
            );
            connecting = false;
            final response = await request.close();
            final body = await utf8.decodeStream(response);
            if (body != 'pong') {
              cutShort.add(body);
            }
            answered++;
          } on Object catch (error) {
            switch (classifyDrainError(error, connecting: connecting)) {
              case DrainOutcome.refusedNew:
                refusedNew++;
                return;
              case DrainOutcome.closedOnRequest:
                closedOnRequest.add('$error');
              case DrainOutcome.cutShort:
                cutShort.add('$error');
              case null:
                rethrow;
            }
          }
        }
      }();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await engine.stop();
      going = false;
      await load;
      expect(closedOnRequest, isEmpty, reason: 'answered $answered');
      expect(cutShort, isEmpty, reason: 'answered $answered');
      expect(refusedNew, lessThanOrEqualTo(1));
      expect(answered, greaterThan(0));
    });

    test('a streamed response under way when the drain begins ends whole, '
        'its headers already sent left alone', () async {
      final (_, engine) = await serving();
      final port = engine.port!;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/stream'),
      );
      final response = await request.close();
      expect(response.statusCode, 200);
      final body = utf8.decodeStream(response);
      // Headers out, the body still coming: now the drain.
      final stopping = engine.stop();
      expect(await body, [for (var i = 0; i < 10; i++) 'chunk $i\n'].join());
      // The connection ends with the answer: it said nothing of closing, and
      // must not count as one that waits for its next request.
      final rest = Stopwatch()..start();
      await stopping;
      expect(rest.elapsed, lessThan(const Duration(seconds: 2)));
    });

    for (final force in [false, true]) {
      test('after stop(force: $force) the port is free at once', () async {
        final (_, engine) = await serving();
        final port = engine.port!;
        await engine.stop(force: force);
        // Bound again, not shared: it fails while the engine's socket is
        // still bound (and accepting connections nobody serves).
        final again = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        await again.close();
      });
    }

    test(
      'drainGrace zero: the drain as before, still within the timeout',
      () async {
        final (_, engine) = await serving(drainGrace: Duration.zero);
        final watch = Stopwatch()..start();
        await engine.stop();
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );
  });

  group('classifyDrainError', () {
    const reset = OSError('Connection reset by peer', 54);

    test('a raw OSError while connecting is a refused new connection '
        '(tcpNoDelay on a socket the server reset)', () {
      expect(
        classifyDrainError(reset, connecting: true),
        DrainOutcome.refusedNew,
      );
    });

    test('neither is excused after the request was written', () {
      for (final error in [
        reset,
        const SocketException('Connection reset by peer', osError: reset),
      ]) {
        expect(
          classifyDrainError(error, connecting: false),
          DrainOutcome.cutShort,
        );
      }
    });

    test('SocketException and HttpException keep their meaning', () {
      expect(
        classifyDrainError(
          const SocketException('Connection refused'),
          connecting: true,
        ),
        DrainOutcome.refusedNew,
      );
      expect(
        classifyDrainError(
          const HttpException(
            'Connection closed before full header was '
            'received',
          ),
          connecting: false,
        ),
        DrainOutcome.closedOnRequest,
      );
      expect(
        classifyDrainError(
          const HttpException('Connection closed while receiving data'),
          connecting: false,
        ),
        DrainOutcome.cutShort,
      );
    });

    test('anything else is not a drain outcome', () {
      expect(classifyDrainError(StateError('x'), connecting: true), isNull);
    });
  });
}
