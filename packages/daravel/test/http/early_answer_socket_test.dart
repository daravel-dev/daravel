@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:test/test.dart';

import '../support/in_time.dart';
import 'support/raw_exchange.dart';

/// Answers that do not wait for the body of their request, or that are given
/// before there is a [Request]: to a client that reads slowly, on real
/// sockets.
void main() {
  const size = 32 << 20;
  late ServerEngine engine;
  late List<Completer<void>> held;

  /// The server's side of each connection, in the order they came.
  late List<Socket> accepted;

  setUp(() {
    held = [];
    accepted = [];
  });

  /// Serves on a port of the system. [accept] may put a socket of its own
  /// before the one that was accepted.
  /// [shutdownTimeout] ends an answer, so it is long unless a test is about
  /// that: a busy machine takes many seconds for the reads below.
  Future<int> serve({
    Duration shutdownTimeout = const Duration(seconds: 60),
    Duration sendTimeout = const Duration(seconds: 60),
    Socket Function(Socket socket)? accept,
  }) async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router
              ..get('/ping', (_) => 'pong')
              ..get('/hold', (_) async {
                final hold = Completer<void>();
                held.add(hold);
                await hold.future;
                return 'held';
              })
              ..post(
                '/streamed',
                (request) => Response.stream(
                  Stream.fromIterable([
                    for (
                      var left = int.parse(request.query['size'] ?? '$size');
                      left > 0;
                      left -= 50000
                    )
                      Uint8List(min(left, 50000)),
                  ]),
                  contentType: 'application/octet-stream',
                ),
              )
              ..post(
                '/large',
                (request) => Response.bytes(
                  Uint8List(int.parse(request.query['size'] ?? '$size')),
                  contentType: 'application/octet-stream',
                ),
              );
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
        sendTimeout: sendTimeout,
        drainGrace: const Duration(milliseconds: 200),
        maxInFlight: 1,
        maxHeaderLineBytes: 1000,
        shared: false,
      ),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    final system = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await IOOverrides.runZoned(
      engine.start,
      serverSocketBind:
          (_, _, {backlog = 0, v6Only = false, shared = false}) async =>
              _Listener(system, (socket) {
                accepted.add(socket);
                return accept?.call(socket) ?? socket;
              }),
    );
    addTearDown(() => engine.stop(force: true));
    return system.port;
  }

  /// The ends that are not zero, `unresolved` among them.
  Map<String, Object?> ends() => {
    for (final MapEntry(:key, :value) in engine.stopCensus!.toJson().entries)
      if ((StopCensus.ends.contains(key) || key == 'unresolved') && value != 0)
        key: value,
  };

  group('a client that has sent all and closed its side', () {
    for (final (how, stops, rest, every) in const [
      ('', false, 200, null),
      (', also from a server that stops', true, 200, null),
      (', also when it reads on after more than a second', false, 1200, null),
      (', also when it reads for more than a second', false, 300, 4 << 20),
      (
        ', also when it reads for more than a second and the server stops',
        true,
        300,
        4 << 20,
      ),
    ]) {
      test('gets the whole of an answer that did not wait for that'
          '$how', () async {
        final port = await serve();
        final client = await _Client.connect(port, readsOn: false)
          ..send(
            'POST /large HTTP/1.1\r\nHost: x\r\n'
            'Content-Length: 900000\r\n\r\nab',
          );
        // The answer has begun, and is more than the system takes.
        await _until(() => client.length > 0);
        final stopping = stops ? engine.stop() : null;
        client.send('c' * 899998);
        await client.halfClose();
        await Future<void>.delayed(Duration(milliseconds: rest));
        client.resume(
          every: every,
          rest: Duration(milliseconds: rest),
        );
        await client.ended;
        expect(client.length, greaterThan(size));
        await (stopping ?? engine.stop());
        expect(ends(), stops ? {'answered': 1} : isEmpty);
      });
    }

    test('gets the whole of it from a server that stops, also when it reads so '
        'slowly that the buffer of the system hides it', () async {
      final port = await serve();
      final client = await _Client.connect(port, readsOn: false)
        ..send(
          'POST /large HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: 900000\r\n\r\nab',
        );
      await _until(() => client.length > 0);
      final stopping = engine.stop();
      await client.halfClose();
      // Some 160 KB in a second. The system asks for more of the answer once a
      // third of its buffer of megabytes is free.
      client
        ..takesAhead(16 << 10)
        ..resume();
      await Future<void>.delayed(const Duration(seconds: 3));
      client.takesAhead(1 << 20);
      await client.ended;
      expect(client.length, greaterThan(size));
      await stopping;
      expect(ends(), {'answered': 1});
    }, testOn: 'linux');

    for (final (what, limit, leave) in [
      (
        'reads nothing more: it is let go after the send timeout',
        const Duration(seconds: 2),
        (_Client client) {},
      ),
      (
        'closes the connection: it is let go at once',
        const Duration(seconds: 60),
        (_Client client) => client.destroy(),
      ),
    ]) {
      test('and then $what', () async {
        final port = await serve(sendTimeout: limit);
        final client = await _Client.connect(port, readsOn: false)
          ..send(
            'POST /large HTTP/1.1\r\nHost: x\r\n'
            'Content-Length: 900000\r\n\r\nab',
          );
        await _until(() => client.length > 0);
        final watch = Stopwatch()..start();
        await client.halfClose();
        leave(client);
        expect(engine.inFlight, 1);
        // No longer than ten seconds.
        await _until(() => engine.inFlight == 0);
        if (limit < const Duration(seconds: 10)) {
          expect(
            watch.elapsed,
            greaterThan(const Duration(milliseconds: 1500)),
          );
        }
      });
    }

    for (final (what, leave) in [
      ('reads nothing more', (_Client client) {}),
      ('resets the connection', (_Client client) => client.reset()),
      ('closes the connection', (_Client client) => client.destroy()),
    ]) {
      test('and then $what: it holds a stop for a second at most', () async {
        final port = await serve();
        final client = await _Client.connect(port, readsOn: false)
          ..send(
            'POST /large HTTP/1.1\r\nHost: x\r\n'
            'Content-Length: 900000\r\n\r\nab',
          );
        await _until(() => client.length > 0);
        final watch = Stopwatch()..start();
        final stopping = engine.stop();
        await client.halfClose();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        leave(client);
        await stopping;
        expect(watch.elapsed, lessThan(const Duration(milliseconds: 1900)));
        expect(ends(), {'write_failed': 1});
      }, testOn: 'linux');
    }
  });

  for (final (path, stops) in const [
    ('/large', false),
    ('/large', true),
    ('/streamed', false),
    ('/streamed', true),
  ]) {
    test(
      'a client that is still sending and needs more than a second for an '
      'answer that the system took at once: '
      '${stops ? 'a stop does not wait for it' : 'it gets all of it'}: $path',
      () async {
        const size = 400000;
        final client = await _Client.connect(await serve(), readsOn: false)
          ..takesAhead(16 << 10)
          ..send(
            'POST $path?size=$size HTTP/1.1\r\nHost: x\r\n'
            'Content-Length: 900000\r\n\r\nab',
          );
        await _until(() => client.length > 0);
        // Not more often: through so small a window the system sends some 32 KB
        // whenever it has heard nothing for 200 ms.
        final sending = Timer.periodic(
          const Duration(milliseconds: 600),
          (_) => client.send('c'),
        );
        addTearDown(sending.cancel);
        final watch = Stopwatch()..start();
        client.resume();
        if (stops) {
          await engine.stop();
        }
        await client.ended;
        if (stops) {
          expect(watch.elapsed, lessThan(const Duration(milliseconds: 2400)));
        } else {
          expect(client.length, greaterThan(size));
        }
      },
      testOn: 'linux',
    );
  }

  test(
    'a client that is still sending gets all of a streamed answer from a '
    'server that stops, which is counted as one and holds it no longer',
    () async {
      final client = await _Client.connect(await serve());
      client.send(
        'POST /streamed?size=100000 HTTP/1.1\r\nHost: x\r\n'
        'Content-Length: 900000\r\n\r\nab',
      );
      await _until(() => client.length > 0);
      final watch = Stopwatch()..start();
      final stopping = engine.stop();
      for (var i = 0; i < 20; i++) {
        client.send('c' * 10000);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await stopping;
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 1900)));
      await client.ended;
      expect(client.length, greaterThan(100000));
      expect(engine.writeFailures, 0);
      expect(ends(), {'answered': 1});
    },
  );

  test('a connection whose client is still sending behind the whole of a '
      'streamed answer is one of those that are open', () async {
    await expectInTime(() async {
      final client = await _Client.connect(await serve());
      final watch = Stopwatch()..start();
      client.send(
        'POST /streamed?size=100000 HTTP/1.1\r\nHost: x\r\n'
        'Content-Length: 900000\r\n\r\nab',
      );
      await client.ended; // The server has closed its side, and reads on.
      final (atWork, open) = (engine.inFlight, engine.openConnections);
      // For a second.
      final miss = late(
        watch.elapsed,
        const Duration(milliseconds: 900),
        'the look at a connection that ends after a second',
      );
      if (miss != null) {
        await engine.stop();
        return miss;
      }
      expect(atWork, 0);
      expect(open, 1);
      await engine.stop();
      expect(engine.stopCensus!.open, 1);
      expect(ends(), {'answered': 1});
      await _until(() => engine.openConnections == 0);
      return null;
    });
  });

  group('the last thing a server does is to write', () {
    const post =
        'POST /ping HTTP/1.1\r\nHost: x\r\nContent-Length: 900000\r\n\r\nab';
    for (final (what, request, status, end) in [
      ('a 503 that waits for no body', post, 503, 'refused'),
      (
        'a 503 to a request without a body',
        'HEAD /ping HTTP/1.1\r\nHost: x\r\n\r\n',
        503,
        'refused',
      ),
      (
        'a 503 to a request that dart:io never saw',
        'GET /ping HTTP/1.1\r\nHost: x\r\n\r\n',
        503,
        'refused',
      ),
      (
        'a 400',
        'GET /ping HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n',
        400,
        'answered',
      ),
      (
        'a 431',
        'GET /ping HTTP/1.1\r\nHost: x\r\nX-Long: ${'a' * 2000}\r\n\r\n',
        431,
        'answered',
      ),
    ]) {
      for (final reads in [true, false]) {
        test(
          '$what: the stop waits ${reads ? 'until it is out' : 'for a '
                    'second at most when nobody reads it'}',
          () async {
            final port = await serve();
            final hold = status == 503 ? await _Client.connect(port) : null;
            hold?.send('GET /hold HTTP/1.1\r\nHost: x\r\n\r\n');
            await _until(() => held.length == (hold == null ? 0 : 1));
            final client = await _Client.connect(port);
            client.pause();
            await _until(() => accepted.length == (hold == null ? 1 : 2));
            // What the client was sent before fills the buffers of the system.
            accepted.last
              ..add(Uint8List(size))
              ..done.ignore();
            final stopping = engine.stop();
            final watch = Stopwatch()..start();
            client.send(request);
            await Future<void>.delayed(const Duration(milliseconds: 100));
            for (final hold in held) {
              hold.complete();
            }
            await Future<void>.delayed(const Duration(milliseconds: 400));
            if (reads) {
              client.resume();
            }
            await stopping;
            expect(watch.elapsed, lessThan(const Duration(milliseconds: 1900)));
            final said = ends();
            if (hold != null) {
              expect(await hold.status, 200);
              said.update(
                'answered',
                (n) => n! as int == 1 ? 0 : (n as int) - 1,
              );
              said.removeWhere((_, n) => n == 0);
            }
            expect(said, {(reads ? end : 'write_failed'): 1});
            if (reads) {
              expect(await client.status, status);
            }
          },
          testOn: 'linux',
        );
      }
    }
  });

  for (final (what, path, after) in const [
    ('a refusal', '/nowhere', 1000),
    ('a longer answer', '/large?size=400000', 3000),
  ]) {
    test('$what that does not reach its client any more is let go after '
        '${after == 1000 ? 'a second' : 'the send timeout'}', () async {
      final watch = Stopwatch();
      int? closed;
      final port = await serve(
        sendTimeout: const Duration(seconds: 3),
        accept: (socket) =>
            _Unreached(socket, () => closed ??= watch.elapsedMilliseconds),
      );
      final client = await _Client.connect(port)
        ..send(
          'POST $path HTTP/1.1\r\nHost: x\r\n'
          'Content-Length: 900000\r\n\r\nab',
        );
      await _until(() => client.length > 0);
      watch.start();
      await _until(() => closed != null);
      expect(closed, inInclusiveRange(after - 300, after + 900));
    }, testOn: 'linux');
  }

  test('a stop that is forced does not wait for a refusal', () async {
    final port = await serve();
    final client = await _Client.connect(port);
    client.pause();
    await _until(() => accepted.isNotEmpty);
    accepted.last
      ..add(Uint8List(size))
      ..done.ignore();
    final watch = Stopwatch()..start();
    final stopping = engine.stop();
    client.send('GET /ping HTTP/1.1\r\nHost: x\r\nHost: y\r\n\r\n');
    // The grace is over, and the second for the answer has begun.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(engine.stopCensus, isNull);
    unawaited(engine.stop(force: true));
    await stopping;
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 1000)));
    expect(ends(), {'write_failed': 1});
  }, testOn: 'linux');

  for (final (what, adds) in [('head', 0), ('body', 1)]) {
    for (final stops in [false, true]) {
      test(
        'a socket that fails at the $what of an answer that has it to '
        'itself is closed${stops ? ', and a failed write to a stop' : ''}',
        () async {
          final port = await serve(
            accept: (socket) => _FailsToWrite(socket, adds),
          );
          final client = await _Client.connect(port);
          await _until(() => accepted.isNotEmpty);
          final stopping = stops ? engine.stop() : null;
          client.send(
            'POST /large HTTP/1.1\r\nHost: x\r\n'
            'Content-Length: 900000\r\n\r\nab',
          );
          await client.ended.timeout(const Duration(seconds: 5));
          await _until(() => engine.inFlight == 0);
          await (stopping ?? engine.stop());
          expect(ends(), stops ? {'write_failed': 1} : isEmpty);
        },
      );
    }
  }
}

Future<void> _until(bool Function() isSo) async {
  final watch = Stopwatch()..start();
  while (!isSo()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      fail('it did not come to that');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// [_inner], whose connections go through a function first.
final class _Listener extends StreamView<Socket> implements ServerSocket {
  _Listener(this._inner, Socket Function(Socket socket) accept)
    : super(_inner.map(accept));

  final ServerSocket _inner;

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  Future<ServerSocket> close() => _inner.close();
}

/// A connection that throws at what is added after so many times.
final class _FailsToWrite extends StreamView<Uint8List> implements Socket {
  _FailsToWrite(this._inner, this._adds) : super(_inner);

  final Socket _inner;
  int _adds;

  @override
  void add(List<int> data) =>
      _adds-- > 0 ? _inner.add(data) : throw const SocketException('no more');

  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(stream);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  Future<void> get done => _inner.done;

  @override
  InternetAddress get address => _inner.address;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get port => _inner.port;

  @override
  int get remotePort => _inner.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A connection whose system says that nothing of what was sent reaches the
/// client, nor the end of it.
final class _Unreached extends _FailsToWrite {
  _Unreached(Socket socket, this._onDestroy) : super(socket, 1 << 30);

  final void Function() _onDestroy;

  @override
  Uint8List getRawOption(RawSocketOption option) {
    final value = super.getRawOption(option);
    if (option.level == RawSocketOption.levelTcp && option.option == 11) {
      value
        ..[0] =
            4 // The state: FIN_WAIT1.
        ..fillRange(120, 128, 0); // How many bytes were acknowledged.
    }
    return value;
  }

  @override
  void destroy() {
    _onDestroy();
    super.destroy();
  }
}

final class _Client {
  _Client._(this._socket, {required bool readsOn}) {
    _reading = _socket.listen(
      (bytes) {
        if (!readsOn && length == 0) {
          pause();
        }
        length += bytes.length;
        if (_rests case (final every, final rest)? when length >= _restsAt) {
          _restsAt = length + every;
          _reading.pause(Future<void>.delayed(rest));
        }
        // The bytes before the answer are zeros, and nothing comes after it.
        if (bytes.first == 0 && bytes.last == 0) {
          return;
        }
        for (final byte in bytes) {
          if (byte != 0 && _text.length < 1000) {
            _text.writeCharCode(byte);
          }
        }
      },
      onError: (Object _) => _end(),
      onDone: _end,
    );
    _socket.done.ignore();
  }

  /// Unless it [readsOn], it stops with the first bytes. A test that sees them
  /// and stops it then is late: it may have read so much that the system takes
  /// the rest.
  static Future<_Client> connect(int port, {bool readsOn = true}) async {
    // Closed by the tear-down.
    // ignore: close_sinks
    final socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    if (!readsOn) {
      // Linux takes more and more ahead for one that reads now and then, up to
      // 32 MB.
      shrinkReceiveBuffer(socket, 256 << 10);
    }
    return _Client._(socket, readsOn: readsOn);
  }

  final Socket _socket;
  late final StreamSubscription<Uint8List> _reading;
  final StringBuffer _text = StringBuffer();
  final Completer<void> _ended = Completer<void>();

  /// How many bytes came.
  int length = 0;

  Future<void> get ended => _ended.future;

  void _end() {
    if (!_ended.isCompleted) {
      _ended.complete();
    }
  }

  void send(String text) => _socket.add(latin1.encode(text));

  /// Sends no more, once all is sent.
  Future<void> halfClose() => _socket.close();

  /// How much its system takes that it has not read yet.
  void takesAhead(int bytes) => shrinkReceiveBuffer(_socket, bytes);

  void pause() => _reading.pause();

  /// Reads on, and has a [rest] after [every] so many bytes, if any.
  void resume({int? every, Duration rest = Duration.zero}) {
    if (every != null) {
      _rests = (every, rest);
      _restsAt = length + every;
    }
    _reading.resume();
  }

  (int, Duration)? _rests;
  int _restsAt = 0;

  void destroy() => _socket.destroy();

  /// Closes it with a reset: `SO_LINGER` of no time.
  void reset() =>
      (_socket..setRawOption(
            RawSocketOption(
              1,
              13,
              Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
            ),
          ))
          .destroy();

  /// The status of its answer, once the connection has ended.
  Future<int?> get status async {
    await ended.timeout(const Duration(seconds: 10));
    final match = RegExp(r'HTTP/1\.1 (\d{3})').firstMatch('$_text');
    return match == null ? null : int.parse(match[1]!);
  }
}
