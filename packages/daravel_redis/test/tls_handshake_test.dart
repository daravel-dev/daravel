// TLS connections (#854): the connect timeout and close() end a TLS
// handshake the server never answers, and commands run over the socket
// that replaced SecureSocket so it could be ended.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'support/tls.dart';

/// A generous bound for what is to happen at once: only a client that
/// waits for ever, or for its 30-second connect timeout, reaches it.
const Duration _bound = Duration(seconds: 10);

/// A connect timeout no test waits for.
const Duration _forever = Duration(seconds: 30);

/// A TCP server that accepts each connection, reads the client's TLS
/// ClientHello and never answers it.
final class _SilentServer {
  _SilentServer._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      _sockets.add(socket);
      socket.listen(
        (_) {
          if (!_hello.isCompleted) {
            _hello.complete();
          }
        },
        onDone: () {
          if (!ended.isCompleted) {
            ended.complete();
          }
          socket.destroy();
        },
        onError: (Object _) {
          if (!ended.isCompleted) {
            ended.complete();
          }
        },
      );
    });
  }

  static Future<_SilentServer> start() async =>
      _SilentServer._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<Socket> _sockets = [];
  final List<Future<void>> _ended = [];
  final Completer<void> _hello = Completer<void>();

  int get port => _server.port;

  /// Completes once a client's handshake has begun: its first bytes came.
  Future<void> get handshaking => _hello.future.timeout(_bound);

  /// Completes once every connection made before the call is accepted:
  /// they are accepted before the probe it opens, then closes.
  Future<void> acceptedAll() async {
    final probe = await Socket.connect(InternetAddress.loopbackIPv4, port);
    bool accepted(Socket socket) {
      try {
        return socket.remotePort == probe.port;
      } on SocketException {
        // Closed by the client before its accept was handled.
        return false;
      }
    }

    final deadline = DateTime.now().add(_bound);
    while (!_sockets.any(accepted)) {
      if (DateTime.now().isAfter(deadline)) {
        fail('the probe was not accepted');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    probe.destroy();
  }

  /// Completes once the client closed every connection it opened here.
  Future<void> allClosed(String reason) =>
      Future.wait(_ended).timeout(_bound, onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// Runs [body] in a zone where the timer of [duration] fires as it is made:
/// a connect timeout reached before the connect could finish.
R _expired<R>(Duration duration, R Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, made, callback) {
      if (made != duration) {
        return parent.createTimer(zone, made, callback);
      }
      zone.run(callback);
      return parent.createTimer(zone, Duration.zero, () {});
    },
  ),
);

/// A fake Redis over TLS. `AUTH`, `SELECT`, `SET` and `LPUSH` get `+OK`,
/// `GET` what was set; `BLPOP` gets no reply.
final class _TlsRedis {
  _TlsRedis._(this._server) {
    _server.listen((socket) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      sockets.add(socket);
      final decoder = RespDecoder((command) => _answer(socket, command));
      socket.listen(
        decoder.add,
        onDone: () {
          if (!ended.isCompleted) {
            ended.complete();
          }
          socket.destroy();
        },
        onError: (Object _) {
          if (!ended.isCompleted) {
            ended.complete();
          }
        },
      );
    });
  }

  static Future<_TlsRedis> start(String certificates) async => _TlsRedis._(
    await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain('$certificates/cert.pem')
        ..usePrivateKey('$certificates/key.pem'),
    ),
  );

  final SecureServerSocket _server;
  final List<SecureSocket> sockets = [];
  final List<Future<void>> _ended = [];
  final Map<String, String> _values = {};

  /// The commands received, each as its arguments.
  final List<List<Object?>> received = [];
  final List<(String, Completer<void>)> _waiting = [];

  int get port => _server.port;

  /// Completes once a client sent [command].
  Future<void> receivedCommand(String command) {
    final waiter = Completer<void>();
    _waiting.add((command, waiter));
    _check();
    return waiter.future.timeout(_bound);
  }

  void _check() {
    for (final entry in [..._waiting]) {
      if (received.any((args) => args.first == entry.$1)) {
        _waiting.remove(entry);
        entry.$2.complete();
      }
    }
  }

  void _answer(SecureSocket socket, Object? command) {
    final args = command! as List<Object?>;
    received.add(args);
    _check();
    void reply(String resp) => socket.add(utf8.encode(resp));
    switch (args.first) {
      case 'AUTH' || 'SELECT' || 'LPUSH':
        reply('+OK\r\n');
      case 'SET':
        _values['${args[1]}'] = '${args[2]}';
        reply('+OK\r\n');
      case 'GET':
        final value = _values['${args[1]}'];
        reply(
          value == null
              ? '\$-1\r\n'
              : '\$${utf8.encode(value).length}\r\n$value\r\n',
        );
      case 'BLPOP':
        break;
      default:
        reply('-ERR unknown command\r\n');
    }
  }

  /// Completes once the client closed every connection it opened here.
  Future<void> allClosed(String reason) =>
      Future.wait(_ended).timeout(_bound, onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// The timers made in the zone of [run], with their durations; those of
/// [stretch] are made to last an hour.
final class _Timers {
  _Timers({this.stretch});

  final Duration? stretch;
  final List<(Duration, Timer)> made = [];

  R run<R>(R Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(
          zone,
          duration == stretch ? const Duration(hours: 1) : duration,
          callback,
        );
        made.add((duration, timer));
        return timer;
      },
    ),
  );

  /// The timers of [duration] still waiting to fire.
  Iterable<Timer> active(Duration duration) => [
    for (final (made, timer) in made)
      if (made == duration && timer.isActive) timer,
  ];
}

Matcher _exception(Object message) => isA<RedisConnectionException>().having(
  (error) => error.message,
  'message',
  message,
);

void main() {
  final certificates = selfSignedCertificates();
  final otherName = selfSignedCertificates(subjectAltName: 'DNS:redis.invalid');
  if (certificates == null || otherName == null) {
    test('(skipped: openssl is not on the PATH)', () {}, skip: true);
    return;
  }
  setUpAll(() {
    SecurityContext.defaultContext
      ..setTrustedCertificates('$certificates/cert.pem')
      ..setTrustedCertificates('$otherName/cert.pem');
  });
  tearDownAll(() async {
    await deleteTempDirectory(Directory(certificates));
    await deleteTempDirectory(Directory(otherName));
  });

  group('a TLS handshake the server never answers', () {
    test('is ended by the connect timeout, which open() fails '
        'with', () async {
      final server = await _SilentServer.start();
      addTearDown(server.close);
      await expectLater(
        RedisConnection.open(
          RedisConnectionConfig(
            port: server.port,
            tls: true,
            connectTimeout: const Duration(seconds: 1),
          ),
        ),
        throwsA(
          _exception(
            'Cannot connect to rediss://127.0.0.1:${server.port}/0: the TLS '
            'handshake did not finish within 1000ms.',
          ),
        ),
      ).timeout(_bound, onTimeout: () => fail('the handshake still waits'));
      await server.allClosed('the timed-out handshake kept its socket');
    });

    test('is ended at once by cancel, which open() fails with', () async {
      final server = await _SilentServer.start();
      addTearDown(server.close);
      final cancel = Completer<void>();
      final timers = _Timers();

      final opening = timers.run(
        () => RedisConnection.open(
          RedisConnectionConfig(
            port: server.port,
            tls: true,
            connectTimeout: _forever,
          ),
          cancel: cancel.future,
        ),
      );
      final failure = expectLater(
        opening,
        throwsA(_exception('Connection closed.')),
      );
      await server.handshaking;
      cancel.complete();

      await failure.timeout(
        _bound,
        onTimeout: () => fail('the handshake still waits'),
      );
      await server.allClosed('the cancelled handshake kept its socket');
      expect(
        timers.active(_forever),
        isEmpty,
        reason: 'the connect timeout would hold the process',
      );
    });

    test("is ended at once by the client's close(), which fails the "
        'commands waiting for it', () async {
      final server = await _SilentServer.start();
      addTearDown(server.close);
      final client = RedisClient(
        RedisConnectionConfig(
          port: server.port,
          tls: true,
          connectTimeout: _forever,
          commandTimeout: Duration.zero,
        ),
      );
      addTearDown(client.close);

      final failure = expectLater(
        client.command(['PING']),
        throwsA(_exception('Client closed.')),
      );
      await server.handshaking;
      await client.close().timeout(_bound);

      await failure.timeout(
        _bound,
        onTimeout: () => fail('the command still waits for the handshake'),
      );
      await server.allClosed('close() left the handshake open');
    });
  });

  group('the TCP connect', () {
    // Unique, so only the connect timeout is made to expire.
    const limit = Duration(milliseconds: 7001);

    for (final tls in [false, true]) {
      final scheme = tls ? 'rediss' : 'redis';
      test('reaching the connect timeout fails with the step it was in '
          '($scheme)', () async {
        final server = await _SilentServer.start();
        addTearDown(server.close);
        await expectLater(
          _expired(
            limit,
            () => RedisConnection.open(
              RedisConnectionConfig(
                port: server.port,
                tls: tls,
                connectTimeout: limit,
              ),
            ),
          ),
          throwsA(
            _exception(
              'Cannot connect to $scheme://127.0.0.1:${server.port}/0: the '
              'TCP connect did not finish within 7001ms.',
            ),
          ),
        );
        await server.acceptedAll();
        await server.allClosed('the timed-out connect kept its socket');
      });

      test('cancelled before it finishes, fails and leaves no socket '
          '($scheme)', () async {
        final server = await _SilentServer.start();
        addTearDown(server.close);
        await expectLater(
          RedisConnection.open(
            RedisConnectionConfig(
              port: server.port,
              tls: tls,
              connectTimeout: _forever,
            ),
            cancel: Future<void>.value(),
          ),
          throwsA(_exception('Connection closed.')),
        );
        await server.acceptedAll();
        await server.allClosed('the cancelled connect kept its socket');
      });
    }
  });

  group('over TLS', () {
    late _TlsRedis server;
    setUp(() async {
      server = await _TlsRedis.start(certificates);
      addTearDown(server.close);
    });

    RedisConnectionConfig config() => RedisConnectionConfig(
      port: server.port,
      tls: true,
      password: 'secret',
      database: 2,
      connectTimeout: _forever,
      commandTimeout: _bound,
    );

    test('open() authenticates and selects the database, and leaves no '
        'connect timeout waiting', () async {
      final timers = _Timers();
      final connection = await timers.run(() => RedisConnection.open(config()));
      addTearDown(connection.close);

      expect(server.received, [
        ['AUTH', 'secret'],
        ['SELECT', '2'],
      ]);
      expect(timers.active(_forever), isEmpty);
    });

    test('a value larger than the socket buffers goes and comes back '
        'whole, with the commands written behind it in order', () async {
      final connection = await RedisConnection.open(config());
      addTearDown(connection.close);
      final value = List.generate(
        4 * 1024 * 1024,
        (i) => String.fromCharCode(97 + i % 26),
      ).join();

      // Not awaited one by one: the commands after the SET wait behind
      // its partial writes.
      final replies = await Future.wait([
        connection.send(['SET', 'big', value]),
        connection.send(['GET', 'big']),
        for (var i = 0; i < 3; i++) ...[
          connection.send(['SET', 'small', '$i']),
          connection.send(['GET', 'small']),
        ],
      ]);
      expect(replies, [
        'OK',
        value,
        for (var i = 0; i < 3; i++) ...['OK', '$i'],
      ]);
    });

    test('the certificate must name the host connected to', () async {
      // Trusted, but for redis.invalid only.
      final other = await _TlsRedis.start(otherName);
      addTearDown(other.close);
      await expectLater(
        RedisConnection.open(
          RedisConnectionConfig(
            port: other.port,
            tls: true,
            connectTimeout: _forever,
          ),
        ),
        throwsA(
          isA<RedisConnectionException>().having(
            (error) => error.message,
            'message',
            contains('HandshakeException'),
          ),
        ),
      );
    });

    test('close() writes the undo of a command still waiting, then ends '
        'its writing side, and returns once the server closed', () async {
      final connection = await RedisConnection.open(config());
      final waiting = connection.send(
        ['BLPOP', 'jobs', '0'],
        timeout: Duration.zero,
        undo: (_) => ['LPUSH', 'jobs', 'undone'],
      );
      final failure = expectLater(
        waiting,
        throwsA(_exception('Connection closed.')),
      );
      await server.receivedCommand('BLPOP');

      // Not past the wait for the server to close: it closes once this
      // side has ended its writing.
      final timers = _Timers(stretch: RedisConnection.undoCloseTimeout);
      await timers
          .run(connection.close)
          .timeout(_bound, onTimeout: () => fail('the server did not close'));
      await failure;
      expect(server.received.last, ['LPUSH', 'jobs', 'undone']);
      await server.allClosed('the connection stayed open after close()');
    });

    test('a server that closes the connection fails the command waiting '
        'and ends it', () async {
      final connection = await RedisConnection.open(config());
      final waiting = connection.send([
        'BLPOP',
        'jobs',
        '0',
      ], timeout: Duration.zero);
      final failure = expectLater(
        waiting,
        throwsA(isA<RedisConnectionException>()),
      );
      await server.receivedCommand('BLPOP');
      server.sockets.single.destroy();

      await failure.timeout(_bound);
      await connection.done.timeout(_bound);
      expect(connection.isClosed, isTrue);
      await server.allClosed('the client kept its end open');
    });
  });
}
