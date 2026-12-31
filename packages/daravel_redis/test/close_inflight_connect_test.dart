import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'support/tls.dart';

/// A generous bound for what is to happen at once: only a client that
/// waits for ever reaches it.
const Duration _bound = Duration(seconds: 10);

/// A fake Redis whose end of each connection says when the client has
/// closed its own.
///
/// It holds its `AUTH` reply until [releaseAuth] (with `holdAuth`), so a
/// test can close the client while it connects. `CLUSTER SLOTS` names this
/// server for every slot, or the [slots] it is given; with `holdSlots`
/// that reply waits for [releaseSlots]. A `silent` server answers nothing,
/// and one built without `confirmSubscribe` never confirms `SUBSCRIBE`.
final class _Server {
  _Server._(
    this._server, {
    required bool holdAuth,
    required bool holdSlots,
    required bool holdEnd,
    required this.silent,
    required this.confirmSubscribe,
  }) {
    if (!holdAuth) {
      _authReleased.complete();
    }
    if (!holdSlots) {
      _slotsReleased.complete();
    }
    if (!holdEnd) {
      _endReleased.complete();
    }
    _server.listen((socket) {
      final ended = Completer<void>();
      sockets.add((socket, ended.future));
      // A reply written after the client closed its end (an AUTH released
      // once close() returned) is answered with a reset: the listener below
      // sees it as an error, and the socket's `done` fails with it too
      // (ECONNRESET, or EPIPE on Linux, when the reset comes before this
      // side has read the client's FIN, as it can on macOS). The client
      // having gone is what the tests wait for, not a failure (#893).
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      _accepted();
      final decoder = RespDecoder((command) => _answer(socket, command));
      socket.listen(
        decoder.add,
        onDone: () async {
          await _endReleased.future;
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

  static Future<_Server> start({
    bool holdAuth = false,
    bool holdSlots = false,
    bool holdEnd = false,
    bool silent = false,
    bool confirmSubscribe = true,
  }) async => _Server._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    holdAuth: holdAuth,
    holdSlots: holdSlots,
    holdEnd: holdEnd,
    silent: silent,
    confirmSubscribe: confirmSubscribe,
  );

  final ServerSocket _server;
  final bool silent;
  final bool confirmSubscribe;
  final Completer<void> _authReleased = Completer<void>();
  final Completer<void> _slotsReleased = Completer<void>();
  final Completer<void> _endReleased = Completer<void>();

  /// The commands received, by name, in order.
  final List<String> received = [];
  final List<(String, int, Completer<void>)> _waiting = [];
  final List<void Function()> _onAccept = [];

  /// The slot ranges and the port serving each, for `CLUSTER SLOTS`.
  List<(int, int, int)>? slots;

  /// Each connection accepted, in order, with when the client closed it.
  final List<(Socket, Future<void>)> sockets = [];

  int get port => _server.port;

  /// Completes once a client sent [command] [times] times.
  Future<void> receivedCommand(String command, {int times = 1}) {
    final waiter = Completer<void>();
    _waiting.add((command, times, waiter));
    _check();
    return waiter.future;
  }

  void _check() {
    for (final entry in [..._waiting]) {
      final (command, times, waiter) = entry;
      if (received.where((name) => name == command).length >= times) {
        _waiting.remove(entry);
        waiter.complete();
      }
    }
  }

  /// Completes once a client sent `AUTH`.
  Future<void> get authReceived => receivedCommand('AUTH');

  /// Completes once a client sent `CLUSTER SLOTS`.
  Future<void> get slotsReceived => receivedCommand('CLUSTER');

  /// Answers the `AUTH` held so far, and every later one at once.
  void releaseAuth() => _authReleased.complete();

  /// Answers the `CLUSTER SLOTS` held so far, and every later one at once.
  void releaseSlots() => _slotsReleased.complete();

  /// Closes this side of the connections that the client has ended, and of
  /// every later one at once.
  void releaseEnd() => _endReleased.complete();

  void _accepted() {
    for (final callback in [..._onAccept]) {
      callback();
    }
  }

  /// How many connections this server accepted before one the test opens
  /// now. They are accepted in the order they were made, so this counts
  /// every connection the client had made by the time of the call.
  Future<int> connectionsBefore() async {
    final probe = await Socket.connect(InternetAddress.loopbackIPv4, port);
    int? at() {
      for (var i = 0; i < sockets.length; i++) {
        // A connection the client closed before its accept was handled
        // has no remote port left to read; the probe stays open here.
        try {
          if (sockets[i].$1.remotePort == probe.port) {
            return i;
          }
        } on SocketException {
          continue;
        }
      }
      return null;
    }

    final seen = Completer<int>();
    void look() {
      if (at() case final int index when !seen.isCompleted) {
        seen.complete(index);
      }
    }

    _onAccept.add(look);
    look();
    final index = await seen.future.timeout(_bound);
    _onAccept.remove(look);
    probe.destroy();
    return index;
  }

  void _answer(Socket socket, Object? command) {
    final args = command! as List;
    final name = '${args.first}'.toUpperCase();
    received.add(name);
    _check();
    if (silent) {
      return;
    }
    void reply(String resp) => socket.add(latin1.encode(resp));
    switch (name) {
      case 'AUTH':
        unawaited(_authReleased.future.then((_) => reply('+OK\r\n')));
      case 'PING':
        reply('+PONG\r\n');
      case 'SET':
        // Held too with the end: a command that close() undoes.
        unawaited(_endReleased.future.then((_) => reply('+OK\r\n')));
      case 'SMEMBERS':
        reply('*0\r\n');
      case 'CLUSTER':
        final ranges = slots ?? [(0, 16383, port)];
        final map = StringBuffer('*${ranges.length}\r\n');
        for (final (start, end, at) in ranges) {
          map.write(
            '*3\r\n:$start\r\n:$end\r\n'
            '*2\r\n\$9\r\n127.0.0.1\r\n:$at\r\n',
          );
        }
        unawaited(_slotsReleased.future.then((_) => reply('$map')));
      case 'SUBSCRIBE':
        if (confirmSubscribe) {
          final channel = '${args[1]}';
          reply(
            '*3\r\n\$9\r\nsubscribe\r\n'
            '\$${channel.length}\r\n$channel\r\n:1\r\n',
          );
        }
      default:
        reply('\$-1\r\n');
    }
  }

  /// Completes once the client closed every connection it opened here.
  Future<void> allClosed(String reason) =>
      Future.wait([for (final (_, ended) in sockets) ended])
          .timeout(_bound, onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final (socket, _) in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// A TLS server that holds the handshake of each connection until
/// [release], so the client's connect is still under way meanwhile. It
/// never answers a command.
final class _TlsServer {
  _TlsServer._(this._server, this._context) {
    _server.listen((socket) {
      _held.add(socket);
      if (!_accepted.isCompleted) {
        _accepted.complete();
      }
    });
  }

  static Future<_TlsServer> start(String certificates) async => _TlsServer._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    SecurityContext()
      ..useCertificateChain('$certificates/cert.pem')
      ..usePrivateKey('$certificates/key.pem'),
  );

  final ServerSocket _server;
  final SecurityContext _context;
  final List<Socket> _held = [];
  final Completer<void> _accepted = Completer<void>();
  final List<Future<void>> _ended = [];

  int get port => _server.port;

  /// Completes once a client's TCP connection is accepted: its TLS
  /// handshake waits for [release].
  Future<void> get accepted => _accepted.future;

  /// Completes once this side has finished a handshake.
  Future<void> get secured => _secured.future;
  final Completer<void> _secured = Completer<void>();

  /// Completes each held handshake.
  void release() {
    for (final raw in _held) {
      final ended = Completer<void>();
      _ended.add(ended.future);
      void end() {
        if (!ended.isCompleted) {
          ended.complete();
        }
      }

      unawaited(
        SecureSocket.secureServer(raw, _context).then((socket) {
          if (!_secured.isCompleted) {
            _secured.complete();
          }
          socket.listen(
            (_) {},
            onDone: () {
              end();
              socket.destroy();
            },
            onError: (Object _) => end(),
          );
        }, onError: (Object _) => end()),
      );
    }
  }

  /// Completes once the client closed every connection it opened here.
  Future<void> allClosed(String reason) =>
      Future.wait(_ended).timeout(_bound, onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final raw in _held) {
      raw.destroy();
    }
    await _server.close();
  }
}

/// The timers made in the zones of [run], made to last an hour with
/// `stretch` so none fires on its own while a test looks at it.
final class _Timers {
  final List<Timer> made = [];
  final List<Timer> periodic = [];
  Completer<Timer>? _next;

  /// The next timer made.
  Future<Timer> next() => (_next = Completer<Timer>()).future;

  R run<R>(R Function() body, {bool stretch = false}) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(
          zone,
          stretch ? const Duration(hours: 1) : duration,
          callback,
        );
        made.add(timer);
        final next = _next;
        _next = null;
        next?.complete(timer);
        return timer;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        periodic.add(timer);
        return timer;
      },
    ),
  );
}

final Matcher _clientClosed = isA<RedisConnectionException>().having(
  (error) => error.message,
  'message',
  'Client closed.',
);

void main() {
  test('a connect that completes after close() closes its connection and '
      'fails the commands waiting for it', () async {
    final server = await _Server.start(holdAuth: true);
    addTearDown(server.close);
    final client = RedisClient(
      RedisConnectionConfig(port: server.port, password: 'secret'),
    );
    addTearDown(client.close);

    // Two commands share the connection being opened.
    final first = client.command(['PING']);
    final second = client.command(['PING']);
    final failures = [
      expectLater(first, throwsA(_clientClosed)),
      expectLater(second, throwsA(_clientClosed)),
    ];
    await server.authReceived;
    await client.close();
    server.releaseAuth();

    await Future.wait(failures);
    expect(server.sockets, hasLength(1));
    await server.allClosed('the connection opened during close() stayed open');
  });

  test('close() ends a handshake that waits for ever (no command timeout) '
      'and fails the commands waiting for it', () async {
    final server = await _Server.start(holdAuth: true);
    addTearDown(server.close);
    final client = RedisClient(
      RedisConnectionConfig(
        port: server.port,
        password: 'secret',
        commandTimeout: Duration.zero,
      ),
    );
    addTearDown(client.close);

    final pending = client.command(['PING']);
    final failure = expectLater(pending, throwsA(_clientClosed));
    await server.authReceived;
    await client.close().timeout(_bound);
    await failure.timeout(
      _bound,
      onTimeout: () => fail('the command still waits for AUTH'),
    );
    await server.allClosed('close() left the handshake open');
  });

  test('close() during Sentinel discovery ends the Sentinel being asked and '
      'dials no other Sentinel nor the master', () async {
    final sentinels = [
      for (var i = 0; i < 3; i++) await _Server.start(silent: true),
    ];
    for (final sentinel in sentinels) {
      addTearDown(sentinel.close);
    }
    final client = RedisClient(
      RedisConnectionConfig(
        mode: RedisMode.sentinel,
        nodes: [
          for (final sentinel in sentinels)
            (host: '127.0.0.1', port: sentinel.port),
        ],
        commandTimeout: Duration.zero,
      ),
    );
    addTearDown(client.close);

    final pending = client.command(['PING']);
    final failure = expectLater(pending, throwsA(_clientClosed));
    await sentinels.first.receivedCommand('SENTINEL');
    await client.close().timeout(_bound);
    await failure.timeout(
      _bound,
      onTimeout: () => fail('the command still waits for the Sentinel'),
    );

    await sentinels.first.allClosed('the asked Sentinel kept its connection');
    for (final other in sentinels.skip(1)) {
      expect(await other.connectionsBefore(), 0, reason: 'dialed after close');
    }
  });

  group('close() during a TLS handshake', () {
    final certificates = selfSignedCertificates();
    if (certificates == null) {
      test('(skipped: openssl is not on the PATH)', () {}, skip: true);
      return;
    }
    setUpAll(() {
      SecurityContext.defaultContext.setTrustedCertificates(
        '$certificates/cert.pem',
      );
    });
    tearDownAll(() => deleteTempDirectory(Directory(certificates)));

    Future<(_TlsServer, RedisClient)> connecting({String? password}) async {
      final server = await _TlsServer.start(certificates);
      addTearDown(server.close);
      final client = RedisClient(
        RedisConnectionConfig(
          port: server.port,
          tls: true,
          password: password,
          commandTimeout: Duration.zero,
          connectTimeout: const Duration(seconds: 30),
        ),
      );
      addTearDown(client.close);
      return (server, client);
    }

    test('ends it at once, and the connection never goes on to '
        'AUTH', () async {
      final (server, client) = await connecting(password: 'secret');
      final failure = expectLater(
        client.command(['PING']),
        throwsA(_clientClosed),
      );
      await server.accepted;
      await client.close();
      server.release();

      await failure.timeout(
        _bound,
        onTimeout: () => fail('the connection went on to AUTH'),
      );
      await server.allClosed('the late connection stayed open');
    });

    test('just as the handshake completes closes the connection and fails '
        'the command waiting for it', () async {
      // The server has finished its side: the client's is done or about
      // to be, ended by the cancel or closed once its socket is open.
      final (server, client) = await connecting(password: 'secret');
      final failure = expectLater(
        client.command(['PING']),
        throwsA(_clientClosed),
      );
      await server.accepted;
      server.release();
      await server.secured.timeout(_bound);
      await client.close();

      await failure.timeout(_bound);
      await server.allClosed('the connection stayed open');
    });

    test('fails the command waiting for it', () async {
      final (server, client) = await connecting();
      final failure = expectLater(
        client.command(['PING']),
        throwsA(_clientClosed),
      );
      await server.accepted;
      await client.close();
      server.release();

      await failure.timeout(_bound);
      await server.allClosed('the late connection stayed open');
    });

    test('fails dedicated()', () async {
      final (server, client) = await connecting();
      final failure = expectLater(client.dedicated(), throwsA(_clientClosed));
      await server.accepted;
      await client.close();
      server.release();

      await failure.timeout(_bound);
      await server.allClosed('the late connection stayed open');
    });

    test('fails connect()', () async {
      final (server, client) = await connecting();
      final failure = expectLater(
        (client as RedisNodeClient).connect(),
        throwsA(_clientClosed),
      );
      await server.accepted;
      await client.close();
      server.release();

      await failure.timeout(_bound);
      await server.allClosed('the late connection stayed open');
    });
  });

  group('RedisConnection.open()', () {
    test('closes the connection when connected throws', () async {
      final server = await _Server.start();
      addTearDown(server.close);
      await expectLater(
        RedisConnection.open(
          RedisConnectionConfig(port: server.port),
          connected: (_) => throw StateError('refused'),
        ),
        throwsStateError,
      );
      // open() fails once the client closed its socket, which may be
      // before this server has handled the accept: wait for it.
      expect(await server.connectionsBefore(), 1);
      await server.allClosed('the socket outlived the failed open()');
    });

    test('fails instead of returning a connection closed before it '
        'returns', () async {
      final server = await _Server.start();
      addTearDown(server.close);
      await expectLater(
        RedisConnection.open(
          RedisConnectionConfig(port: server.port),
          connected: (connection) => unawaited(connection.close()),
        ),
        throwsA(
          isA<RedisConnectionException>().having(
            (error) => error.message,
            'message',
            'Connection closed.',
          ),
        ),
      );
      expect(await server.connectionsBefore(), 1);
      await server.allClosed('the closed connection kept its socket');
    });
  });

  test('a cluster closed while it reads the slot map connects no node '
      'afterwards', () async {
    // The first seed connects slowly; the second would answer at once.
    final slow = await _Server.start(holdAuth: true);
    addTearDown(slow.close);
    final fast = await _Server.start();
    addTearDown(fast.close);
    final client = RedisClient(
      RedisConnectionConfig(
        password: 'secret',
        mode: RedisMode.cluster,
        nodes: [
          (host: '127.0.0.1', port: slow.port),
          (host: '127.0.0.1', port: fast.port),
        ],
      ),
    );
    addTearDown(client.close);

    final pending = client.command(['GET', 'key']);
    final failure = expectLater(pending, throwsA(_clientClosed));
    await slow.authReceived;
    await client.close();
    slow.releaseAuth();

    await failure;
    await slow.allClosed('the slow seed kept its connection');
    expect(
      await fast.connectionsBefore(),
      0,
      reason: 'no node connected after close()',
    );
  });

  for (final mode in [RedisMode.standalone, RedisMode.cluster]) {
    test('subscribe() on a closed ${mode.name} client throws', () async {
      final server = await _Server.start();
      addTearDown(server.close);
      final client = RedisClient(
        RedisConnectionConfig(
          port: server.port,
          mode: mode,
          nodes: [
            if (mode == RedisMode.cluster)
              (host: '127.0.0.1', port: server.port),
          ],
        ),
      );
      await client.close();

      expect(() => client.subscribe(['news']), throwsA(_clientClosed));
      expect(await server.connectionsBefore(), 0);
    });
  }

  test('a subscription whose SUBSCRIBE is not confirmed in time closes '
      'that connection before it tries again', () async {
    final server = await _Server.start(confirmSubscribe: false);
    addTearDown(server.close);
    final client = RedisClient(
      RedisConnectionConfig(
        port: server.port,
        connectTimeout: const Duration(milliseconds: 100),
      ),
    );
    addTearDown(client.close);

    final subscription = client.subscribe(['news']);
    await server.receivedCommand('SUBSCRIBE', times: 2).timeout(_bound);
    await server.sockets.first.$2.timeout(
      _bound,
      onTimeout: () => fail('the unconfirmed connection stayed open'),
    );
    await subscription.cancel();
    await client.close();
    await server.allClosed('a subscription connection stayed open');
  });

  test('cancel() ends the wait for the SUBSCRIBE confirmation', () async {
    final server = await _Server.start(confirmSubscribe: false);
    addTearDown(server.close);
    final client = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(client.close);

    final timers = _Timers();
    final subscription = timers.run(
      () => client.subscribe(['news']),
      stretch: true,
    );
    await server.receivedCommand('SUBSCRIBE').timeout(_bound);
    expect(timers.made.where((timer) => timer.isActive), isNotEmpty);

    await subscription.cancel();
    expect(
      timers.made.where((timer) => timer.isActive),
      isEmpty,
      reason: 'the confirmation timeout would hold the process',
    );
    await server.allClosed('the subscription kept its connection');
  });

  test("cancel() stops the subscription's pause before it connects "
      'again', () async {
    final server = await _Server.start();
    addTearDown(server.close);
    final client = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(client.close);

    final timers = _Timers();
    final subscription = timers.run(
      () => client.subscribe(['news']),
      stretch: true,
    );
    await subscription.ready;
    // The server drops the connection: the subscription pauses (a timer
    // stretched to an hour here) before it connects again.
    final pause = timers.next();
    server.sockets.single.$1.destroy();
    final timer = await pause.timeout(_bound);
    expect(timer.isActive, isTrue);

    await subscription.cancel();
    expect(timer.isActive, isFalse, reason: 'the pause would hold the process');
  });

  test('a broadcast relay on a closed client fails to start and leaves no '
      'heartbeat timer', () async {
    final server = await _Server.start();
    addTearDown(server.close);
    final open = RedisClient(RedisConnectionConfig(port: server.port));
    addTearDown(open.close);
    final closed = RedisClient(RedisConnectionConfig(port: server.port));
    await closed.close();
    final relay = RedisBroadcastRelay(
      closed,
      state: RedisChannelState(open, server: 'one'),
    );

    final timers = _Timers();
    await expectLater(
      timers.run(() => relay.start((_, _) {})),
      throwsA(_clientClosed),
    );
    expect(server.received, contains('EVALSHA'), reason: 'the heartbeat ran');
    expect(timers.periodic.where((timer) => timer.isActive), isEmpty);
    await relay.close();
  });

  test('close() of a cluster whose slot map changes meanwhile closes every '
      'node, and connects none afterwards', () async {
    // A seed, a node the first map names and the second drops, and a node
    // only the second map names.
    final dropped = await _Server.start(holdSlots: true);
    addTearDown(dropped.close);
    final added = await _Server.start();
    addTearDown(added.close);
    final seed = await _Server.start(holdEnd: true);
    addTearDown(seed.close);
    seed.slots = [(0, 8191, dropped.port), (8192, 16000, seed.port)];
    dropped.slots = [(0, 16383, added.port)];
    final client = RedisClient(
      RedisConnectionConfig(
        mode: RedisMode.cluster,
        nodes: [(host: '127.0.0.1', port: seed.port)],
      ),
    );
    addTearDown(client.close);
    String keyIn(int from, int to) {
      for (var i = 0; ; i++) {
        final slot = client.slot('k$i')!;
        if (slot >= from && slot <= to) {
          return 'k$i';
        }
      }
    }

    // The client knows the seed's node, then the dropped one.
    await client.command(['GET', keyIn(0, 8191)]);
    final nodes = await client.masterClients();
    expect([
      for (final node in nodes) node.config.port,
    ], unorderedEquals([dropped.port, seed.port]));

    // close() waits on the seed's node until the server has read what undoes
    // a command without a reply, and has closed its side.
    final seedNode = nodes.firstWhere((node) => node.config.port == seed.port);
    final setting = expectLater(
      seedNode.command(['SET', 'k', 'v'], undo: (_) => ['DEL', 'k']),
      throwsA(isA<RedisConnectionException>()),
    );
    await seed.receivedCommand('SET');

    // A slot map read, in flight on the dropped node, and a command of a
    // slot no node serves yet, waiting for that read.
    final refreshing = (client as RedisClusterClient).refresh();
    await dropped.slotsReceived;
    final orphan = client.command(['GET', keyIn(16001, 16383)]);
    final orphanFails = expectLater(orphan, throwsA(_clientClosed));

    var closed = false;
    final closing = client.close().whenComplete(() => closed = true);
    dropped.releaseSlots();
    await refreshing;
    expect(closed, isFalse, reason: 'close() was to wait on the seed');
    seed.releaseEnd();

    await closing;
    await orphanFails;
    await setting;
    await seed.allClosed('the seed kept a connection');
    await dropped.allClosed('the dropped node kept a connection');
    expect(
      await added.connectionsBefore(),
      0,
      reason: 'no node connected after close()',
    );
  });
}
