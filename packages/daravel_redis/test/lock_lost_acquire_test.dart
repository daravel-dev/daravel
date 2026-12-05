import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// A lock whose `SET NX` gets no reply in time is not left taken (#564).
///
/// The command was sent before the server stopped answering, so the server
/// runs it when it goes on, for a caller that was told it failed: nobody
/// holds the lock, and nobody else gets it until its TTL. The store sends
/// an owner-checked release behind the `SET` on the same connection before
/// it gives the connection up, so the server runs one after the other.
void main() {
  late HungRedis server;
  late RedisClient client;
  late RedisStore store;

  setUp(() async {
    server = await HungRedis.start();
    client = RedisClient(
      RedisConnectionConfig.fromUrl('redis://127.0.0.1:${server.port}')
          .copyWith(commandTimeout: const Duration(milliseconds: 200)),
    );
    store = RedisStore(client);
  });
  tearDown(() async {
    await client.close();
    await server.close();
  });

  const minute = Duration(minutes: 1);

  test('a lock whose SET timed out is free when the server goes on', () async {
    // Connected before the server hangs.
    expect(await store.acquireLock('warm', 'w', minute), isTrue);
    server.freeze();
    await expectLater(
      store.acquireLock('job', 'owner-1', minute),
      throwsA(
        isA<RedisConnectionException>().having(
          (error) => error.message,
          'message',
          contains('timed out'),
        ),
      ),
    );
    server.resume();
    await server.settled();
    expect(await store.lockOwner('job'), isNull);
    expect(await store.acquireLock('job', 'owner-2', minute), isTrue);
    // The server ran the SET, then the release, on one connection.
    final late = server.ran.where((entry) => entry.$2.contains('owner-1'));
    expect(late.map((entry) => entry.$2.first), ['SET', 'EVAL']);
    expect(late.map((entry) => entry.$1).toSet(), hasLength(1));
  });

  test('also when the timeout of another command closed the '
      'connection', () async {
    expect(await store.acquireLock('warm', 'w', minute), isTrue);
    server.freeze();
    final ping = client.command([
      'PING',
    ], timeout: const Duration(milliseconds: 50));
    final lock = store.acquireLock('job', 'owner-1', minute);
    await expectLater(ping, throwsA(isA<RedisConnectionException>()));
    await expectLater(
      lock,
      throwsA(
        isA<RedisConnectionException>().having(
          (error) => error.message,
          'message',
          'Connection closed.',
        ),
      ),
    );
    server.resume();
    await server.settled();
    expect(await store.lockOwner('job'), isNull);
  });

  test('a lock someone else holds stays theirs', () async {
    expect(await store.acquireLock('job', 'other', minute), isTrue);
    server.freeze();
    await expectLater(
      store.acquireLock('job', 'owner-1', minute),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    expect(await store.lockOwner('job'), 'other');
  });

  test('the caller can take the lock afterwards, and keeps it', () async {
    expect(await store.acquireLock('warm', 'w', minute), isTrue);
    server.freeze();
    await expectLater(
      store.acquireLock('job', 'owner-1', minute),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    expect(await store.acquireLock('job', 'owner-1', minute), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await store.lockOwner('job'), 'owner-1');
  });

  test('a command without an undo is sent as before: nothing follows '
      'it', () async {
    expect(await client.command(['PING']), 'PONG');
    server.freeze();
    await expectLater(
      client.command(['SET', 'plain', 'v']),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    expect(server.data['plain'], 'v');
    expect(server.ran.map((entry) => entry.$2.first), ['PING', 'SET']);
  });

  test('a command that was not written when the connection closes sends '
      'no undo', () async {
    final connection = await client.dedicated();
    final reply = connection.send(['SET', 'a', '1'], undo: ['DEL', 'a']);
    unawaited(connection.close());
    await expectLater(reply, throwsA(isA<RedisConnectionException>()));
    await server.settled();
    expect(server.ran, isEmpty);
  });

  test('closing a connection with a written command sends its undo, in '
      'the order of the commands', () async {
    final connection = await client.dedicated();
    server.freeze();
    final replies = [
      connection.send(['SET', 'a', '1'], undo: ['DEL', 'a']),
      connection.send(['SET', 'b', '1']),
      connection.send(['SET', 'c', '1'], undo: ['DEL', 'c']),
    ];
    for (final reply in replies) {
      unawaited(reply.then<void>((_) {}, onError: (Object _) {}));
    }
    // Written: the microtask of the first send has run.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await connection.close();
    server.resume();
    await server.settled();
    expect(server.ran.map((entry) => entry.$2.take(2).join(' ')), [
      'SET a',
      'SET b',
      'SET c',
      'DEL a',
      'DEL c',
    ]);
    expect(server.data.keys, ['b']);
  });

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'a paused server (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  group('against Redis', tags: ['integration'], () {
    test('a lock whose SET timed out while the server was paused is free '
        'when it goes on', () async {
      final config = RedisConnectionConfig.fromUrl(url);
      final admin = RedisClient(
        config.copyWith(commandTimeout: const Duration(seconds: 5)),
      );
      final quick = RedisClient(
        config.copyWith(commandTimeout: const Duration(milliseconds: 200)),
      );
      addTearDown(admin.close);
      addTearDown(quick.close);
      final real = RedisStore(
        quick,
        prefix: 'test_${Random().nextInt(1 << 32)}_',
      );
      addTearDown(
        () => RedisStore(admin, prefix: real.prefix).forceReleaseLock('job'),
      );
      // Connected before the server pauses.
      expect(
        await real.acquireLock('warm', 'w', const Duration(seconds: 1)),
        isTrue,
      );
      await admin.command(['CLIENT', 'PAUSE', 700, 'ALL']);
      await expectLater(
        real.acquireLock('job', 'owner-1', minute),
        throwsA(isA<RedisConnectionException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 900));
      final after = RedisStore(admin, prefix: real.prefix);
      expect(await after.lockOwner('job'), isNull);
      expect(await after.acquireLock('job', 'owner-2', minute), isTrue);
    });
  });
}

/// A Redis that can stop running commands while it still accepts
/// connections and bytes, as a paused or hung server does: what arrives is
/// kept, and run in the order of the connections when it goes on.
final class HungRedis {
  HungRedis._(this._server) {
    _server.listen((socket) {
      final client = _Client(this, _clients.length, socket);
      _clients.add(client);
    });
  }

  /// A server on a free port.
  static Future<HungRedis> start() async =>
      HungRedis._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<_Client> _clients = [];
  bool _frozen = false;

  /// The keys and their values.
  final Map<String, String> data = {};

  /// The commands the server ran, each with the number of its connection.
  final List<(int, List<String>)> ran = [];

  /// The port the server listens on.
  int get port => _server.port;

  /// Stops running commands.
  void freeze() => _frozen = true;

  /// Runs what arrived meanwhile, the oldest connection first.
  void resume() {
    _frozen = false;
    for (final client in List.of(_clients)) {
      client.run();
    }
  }

  /// After the bytes on their way have arrived and run.
  Future<void> settled() =>
      Future<void>.delayed(const Duration(milliseconds: 150));

  /// Stops the server.
  Future<void> close() async {
    for (final client in _clients) {
      client.socket.destroy();
    }
    await _server.close();
  }

  Object? _run(List<String> args) {
    switch (args.first.toUpperCase()) {
      case 'PING':
        return 'PONG';
      case 'SET':
        if (args.contains('NX') && data.containsKey(args[1])) {
          return null;
        }
        data[args[1]] = args[2];
        return 'OK';
      case 'GET':
        return _Bulk(data[args[1]]);
      case 'DEL':
        return args.skip(1).where((key) => data.remove(key) != null).length;
      case 'EVALSHA':
        return const _Error('NOSCRIPT No matching script.');
      case 'EVAL':
        // The release of a lock: delete the key if the owner holds it.
        if (data[args[3]] == args[4]) {
          data.remove(args[3]);
          return 1;
        }
        return 0;
      default:
        return 'OK';
    }
  }
}

final class _Bulk {
  const _Bulk(this.value);
  final String? value;
}

final class _Error {
  const _Error(this.message);
  final String message;
}

final class _Client {
  _Client(this.server, this.number, this.socket) {
    socket.listen(
      (chunk) {
        _buffer.add(chunk);
        run();
      },
      onError: (Object _) {},
      onDone: () {
        // The client has finished writing: answer what it sent, then
        // close this side, as Redis does.
        _ended = true;
        run();
      },
    );
    // A reply to a client that has gone is dropped.
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
  }

  final HungRedis server;
  final int number;
  final Socket socket;
  final BytesBuilder _buffer = BytesBuilder();
  bool _ended = false;

  void run() {
    if (server._frozen) {
      return;
    }
    final bytes = _buffer.takeBytes();
    var at = 0;
    while (true) {
      final parsed = _command(bytes, at);
      if (parsed == null) {
        break;
      }
      at = parsed.$2;
      server.ran.add((number, parsed.$1));
      final reply = server._run(parsed.$1);
      try {
        socket.add(utf8.encode(_encode(reply)));
      } on Object {
        // The client closed its side.
      }
    }
    _buffer.add(Uint8List.sublistView(bytes, at));
    if (_ended) {
      unawaited(socket.close().then<void>((_) {}, onError: (Object _) {}));
    }
  }

  static String _encode(Object? reply) => switch (reply) {
    null =>
      r'$-1'
          '\r\n',
    final int number => ':$number\r\n',
    _Error(:final message) => '-$message\r\n',
    _Bulk(value: null) =>
      r'$-1'
          '\r\n',
    _Bulk(:final String value) =>
      '\$${utf8.encode(value).length}\r\n$value\r\n',
    _ => '+$reply\r\n',
  };

  /// The command at [at] and where the next one starts, or null when it
  /// has not arrived whole.
  static (List<String>, int)? _command(Uint8List bytes, int at) {
    (String, int)? line(int from) {
      for (var i = from; i + 1 < bytes.length; i++) {
        if (bytes[i] == 13 && bytes[i + 1] == 10) {
          return (ascii.decode(Uint8List.sublistView(bytes, from, i)), i + 2);
        }
      }
      return null;
    }

    final head = line(at);
    if (head == null) {
      return null;
    }
    final count = int.parse(head.$1.substring(1));
    var next = head.$2;
    final args = <String>[];
    for (var i = 0; i < count; i++) {
      final size = line(next);
      if (size == null) {
        return null;
      }
      final length = int.parse(size.$1.substring(1));
      final end = size.$2 + length;
      if (end + 2 > bytes.length) {
        return null;
      }
      args.add(utf8.decode(Uint8List.sublistView(bytes, size.$2, end)));
      next = end + 2;
    }
    return (args, next);
  }
}
