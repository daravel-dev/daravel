import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A server that holds its `AUTH` reply until [releaseAuth] (when built
/// with `holdAuth`), so a test can close the client while it connects, and
/// whose end of each connection says when the client has closed its own.
///
/// `CLUSTER SLOTS` names this server for every slot, or the [slots] it is
/// given; with `holdSlots` that reply waits for [releaseSlots].
final class _Server {
  _Server._(this._server, {required bool holdAuth, required bool holdSlots}) {
    if (!holdAuth) {
      _released.complete();
    }
    if (!holdSlots) {
      _slotsReleased.complete();
    }
    _server.listen((socket) {
      final ended = Completer<void>();
      sockets.add((socket, ended.future));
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

  static Future<_Server> start({
    bool holdAuth = false,
    bool holdSlots = false,
  }) async => _Server._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    holdAuth: holdAuth,
    holdSlots: holdSlots,
  );

  final ServerSocket _server;
  final Completer<void> _authReceived = Completer<void>();
  final Completer<void> _released = Completer<void>();
  final Completer<void> _slotsReceived = Completer<void>();
  final Completer<void> _slotsReleased = Completer<void>();

  /// The slot ranges and the port serving each, for `CLUSTER SLOTS`.
  List<(int, int, int)>? slots;

  /// Each connection accepted, with when the client closed it.
  final List<(Socket, Future<void>)> sockets = [];

  int get port => _server.port;

  /// Completes once a client sent `AUTH`.
  Future<void> get authReceived => _authReceived.future;

  /// Answers the `AUTH` held so far, and every later one at once.
  void releaseAuth() => _released.complete();

  /// Completes once a client sent `CLUSTER SLOTS`.
  Future<void> get slotsReceived => _slotsReceived.future;

  /// Answers the `CLUSTER SLOTS` held so far, and every later one at once.
  void releaseSlots() => _slotsReleased.complete();

  void _answer(Socket socket, Object? command) {
    final args = command! as List;
    void reply(String resp) => socket.add(latin1.encode(resp));
    switch ('${args.first}'.toUpperCase()) {
      case 'AUTH':
        if (!_authReceived.isCompleted) {
          _authReceived.complete();
        }
        unawaited(_released.future.then((_) => reply('+OK\r\n')));
      case 'PING':
        reply('+PONG\r\n');
      case 'CLUSTER':
        if (!_slotsReceived.isCompleted) {
          _slotsReceived.complete();
        }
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
        final channel = '${args[1]}';
        reply(
          '*3\r\n\$9\r\nsubscribe\r\n'
          '\$${channel.length}\r\n$channel\r\n:1\r\n',
        );
      default:
        reply('\$-1\r\n');
    }
  }

  /// Completes once the client closed every connection it opened here.
  Future<void> allClosed(String reason) =>
      Future.wait([for (final (_, ended) in sockets) ended])
          .timeout(const Duration(seconds: 2), onTimeout: () => fail(reason));

  Future<void> close() async {
    for (final (socket, _) in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

final Matcher _clientClosed = isA<RedisConnectionException>().having(
  (error) => error.message,
  'message',
  contains('Client closed.'),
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
    expect(fast.sockets, isEmpty, reason: 'no node connected after close()');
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
      expect(server.sockets, isEmpty);
    });
  }

  test('close() of a cluster whose slot map changes meanwhile closes every '
      'node, and connects none afterwards', () async {
    // A seed, a node the first map names and the second drops, and a node
    // only the second map names.
    final dropped = await _Server.start(holdSlots: true);
    addTearDown(dropped.close);
    final added = await _Server.start();
    addTearDown(added.close);
    final seed = await _Server.start();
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

    // close() waits on the seed's node while a subscription's listener is
    // paused: the subscription's stream ends only once the listener resumes.
    final seedNode = nodes.firstWhere((node) => node.config.port == seed.port);
    final subscription = seedNode.subscribe(['news']);
    final listener = subscription.messages.listen((_) {})..pause();
    await subscription.ready;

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
    listener.resume();

    await closing;
    await orphanFails;
    await listener.cancel();
    await seed.allClosed('the seed kept a connection');
    await dropped.allClosed('the dropped node kept a connection');
    expect(added.sockets, isEmpty, reason: 'no node connected after close()');
  });
}
