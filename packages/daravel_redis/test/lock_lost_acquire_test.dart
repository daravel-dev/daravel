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
/// a release behind the `SET` on the same connection before it gives the
/// connection up, so the server runs one after the other; the release
/// removes the lock only when it is held for the owner with the time left
/// that this `SET` would have left it.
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

  test('a lock its owner has held since before stays', () async {
    expect(await store.acquireLock('job', 'owner-1', minute), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    server.freeze();
    // The same owner asks again and gets no reply.
    await expectLater(
      store.acquireLock('job', 'owner-1', minute),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    // The second SET took nothing, and the release behind it sees a lock
    // that has run for longer than that SET has waited.
    expect(
      server.ran
          .where((entry) => entry.$2.contains('owner-1'))
          .map((entry) => entry.$2.first),
      ['SET', 'SET', 'EVAL'],
    );
    expect(await store.lockOwner('job'), 'owner-1');
    expect(await store.acquireLock('job', 'owner-2', minute), isFalse);
  });

  test('nor is a lock of its owner with more time left than this SET '
      'would have left it released', () async {
    expect(
      await store.acquireLock('job', 'owner-1', const Duration(seconds: 30)),
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    server.freeze();
    await expectLater(
      store.acquireLock('job', 'owner-1', const Duration(seconds: 5)),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    expect(await store.lockOwner('job'), 'owner-1');
  });

  test('nor one without a time to live', () async {
    // As another client may have set it, for good.
    expect(await client.command(['SET', 'job', 'owner-1', 'NX']), 'OK');
    server.freeze();
    // Shorter than the time the SET waits: the release allows any time
    // to live up to this one.
    await expectLater(
      store.acquireLock('job', 'owner-1', const Duration(milliseconds: 100)),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    expect(await store.lockOwner('job'), 'owner-1');
  });

  test('a SET the server ran at once, whose reply got lost, is released '
      'when the timeout comes', () async {
    expect(await store.acquireLock('warm', 'w', minute), isTrue);
    server.mute();
    await expectLater(
      store.acquireLock('job', 'owner-1', minute),
      throwsA(isA<RedisConnectionException>()),
    );
    await server.settled();
    // The lock had run for as long as the SET waited when the release
    // came: still what that SET left.
    expect(server.data.keys, ['warm']);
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
    final reply = connection.send(['SET', 'a', '1'], undo: (_) => ['DEL', 'a']);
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
      connection.send(['SET', 'a', '1'], undo: (_) => ['DEL', 'a']),
      connection.send(['SET', 'b', '1']),
      connection.send(['SET', 'c', '1'], undo: (_) => ['DEL', 'c']),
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

  test('an undo that throws sends nothing, and the connection is closed '
      'all the same with the other undo sent', () async {
    final connection = await client.dedicated();
    server.freeze();
    final replies = [
      connection.send([
        'SET',
        'a',
        '1',
      ], undo: (_) => throw StateError('No undo.')),
      connection.send(['SET', 'b', '1'], undo: (_) => ['DEL', 'b']),
    ];
    for (final reply in replies) {
      unawaited(reply.then<void>((_) {}, onError: (Object _) {}));
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await connection.close();
    expect(connection.isClosed, isTrue);
    await expectLater(replies[0], throwsA(isA<RedisConnectionException>()));
    await expectLater(replies[1], throwsA(isA<RedisConnectionException>()));
    server.resume();
    await server.settled();
    expect(server.ran.map((entry) => entry.$2.take(2).join(' ')), [
      'SET a',
      'SET b',
      'DEL b',
    ]);
    expect(server.data.keys, ['a']);
  });

  test('a time to live under a millisecond is one millisecond, in the SET '
      'and in the release behind it', () async {
    expect(await client.command(['PING']), 'PONG');
    server.freeze();
    await expectLater(
      store.acquireLock('job', 'owner-1', const Duration(microseconds: 500)),
      throwsA(isA<RedisConnectionException>()),
    );
    server.resume();
    await server.settled();
    final sent = [
      for (final entry in server.ran)
        if (entry.$2.contains('owner-1')) entry.$2,
    ];
    expect(sent.map((args) => args.first), ['SET', 'EVAL']);
    expect(sent[0].sublist(3), ['PX', '1', 'NX']);
    // EVAL, the script, 1, the key, the owner, the time to live, the span.
    expect(sent[1][5], '1');
    expect(int.parse(sent[1][6]), inInclusiveRange(251, 1000));
  });

  test('close waits for the server to take the undo, no longer than '
      'undoCloseTimeout', () async {
    final connection = await client.dedicated();
    server.freeze();
    final reply = connection.send(['SET', 'a', '1'], undo: (_) => ['DEL', 'a']);
    unawaited(reply.then<void>((_) {}, onError: (Object _) {}));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final watch = Stopwatch()..start();
    // The server stays as it is: it never closes its side.
    await connection.close();
    expect(
      watch.elapsed,
      allOf(
        greaterThanOrEqualTo(
          RedisConnection.undoCloseTimeout - const Duration(milliseconds: 50),
        ),
        lessThan(RedisConnection.undoCloseTimeout * 2),
      ),
    );
    server.resume();
    await server.settled();
    expect(server.ran.map((entry) => entry.$2.take(2).join(' ')), [
      'SET a',
      'DEL a',
    ]);
  });

  test('close returns once the server has closed its side', () async {
    final connection = await client.dedicated();
    server.freeze();
    final reply = connection.send(['SET', 'a', '1'], undo: (_) => ['DEL', 'a']);
    unawaited(reply.then<void>((_) {}, onError: (Object _) {}));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final watch = Stopwatch()..start();
    final closed = connection.close();
    // The server goes on: it runs both, sees that this side has finished
    // writing and closes its own.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    server.resume();
    await closed;
    expect(
      watch.elapsed,
      lessThan(
        RedisConnection.undoCloseTimeout - const Duration(milliseconds: 50),
      ),
    );
    expect(server.data, isEmpty);
  });

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'a busy server (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }

  group('against Redis', tags: ['integration'], () {
    late RedisClient admin;
    late RedisStore real;
    late RedisStore after;

    setUp(() async {
      final config = RedisConnectionConfig.fromUrl(url);
      admin = RedisClient(
        config.copyWith(commandTimeout: const Duration(seconds: 10)),
      );
      final quick = RedisClient(
        config.copyWith(commandTimeout: const Duration(milliseconds: 200)),
      );
      addTearDown(admin.close);
      addTearDown(quick.close);
      real = RedisStore(quick, prefix: 'test_${Random().nextInt(1 << 32)}_');
      after = RedisStore(admin, prefix: real.prefix);
      addTearDown(() => after.forceReleaseLock('job'));
      // Connected before the server is busy.
      expect(
        await real.acquireLock('warm', 'w', const Duration(seconds: 1)),
        isTrue,
      );
    });

    /// An acquire of `job` for `owner-1` that times out because the server
    /// is busy, and the server having gone on.
    ///
    /// A server inside a script reads no socket, as one that hangs: the
    /// SET waits in the socket until the script has ended, and so does the
    /// release behind it. (Not CLIENT PAUSE: a paused server still reads,
    /// sees that the client has gone and drops the SET it held back, so
    /// the lock is free there without the release too.)
    Future<void> acquireWhileBusy(Duration ttl) async {
      // The connection the SET goes out on stands before the server is
      // busy (an acquire that timed out before has closed the one there
      // was): a new connection would wait for the reply of its `SELECT`,
      // and the SET would never be written.
      await real.lockOwner('job');
      // A loop of a counted length (the clock stands still inside a
      // script), sized on this server to about a second: five times the
      // command timeout, and well under the five seconds after which the
      // server answers BUSY.
      const loop = 'for i = 1, tonumber(ARGV[1]) do end return 1';
      const sample = 20000000;
      final watch = Stopwatch()..start();
      await admin.command(['EVAL', loop, 0, sample]);
      final sampleMicros = max(1, watch.elapsedMicroseconds);
      final iterations = (sample * 1000000 / sampleMicros).round();
      final busy = admin.command(['EVAL', loop, 0, iterations]);
      // The script has started when the SET arrives.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await expectLater(
        real.acquireLock('job', 'owner-1', ttl),
        throwsA(isA<RedisConnectionException>()),
      );
      await busy;
      // The server has read what waited in the sockets.
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    test('a lock whose SET timed out while the server was busy is free '
        'when it goes on', () async {
      await acquireWhileBusy(minute);
      expect(await after.lockOwner('job'), isNull);
      expect(await after.acquireLock('job', 'owner-2', minute), isTrue);
    });

    test('a lock its owner has held since before stays', () async {
      expect(await after.acquireLock('job', 'owner-1', minute), isTrue);
      await acquireWhileBusy(minute);
      expect(await after.lockOwner('job'), 'owner-1');
    });

    test('nor is one with more time left than this SET would have left '
        'it, or without a time to live, released', () async {
      expect(
        await after.acquireLock('job', 'owner-1', const Duration(hours: 1)),
        isTrue,
      );
      await acquireWhileBusy(minute);
      expect(await after.lockOwner('job'), 'owner-1');
      await admin.command(['PERSIST', '${real.prefix}job']);
      await acquireWhileBusy(const Duration(milliseconds: 100));
      expect(await after.lockOwner('job'), 'owner-1');
    });

    test('a lock someone else holds stays theirs', () async {
      expect(await after.acquireLock('job', 'owner-2', minute), isTrue);
      await acquireWhileBusy(minute);
      expect(await after.lockOwner('job'), 'owner-2');
    });
  });
}

/// A Redis that can stop running commands while it still accepts
/// connections and bytes, as a server that hangs does (a stopped process,
/// one inside a long script): what arrives is kept, and run in the order
/// of the connections when it goes on.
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
  bool _muted = false;
  final Stopwatch _clock = Stopwatch()..start();

  /// When the keys set with `PX` expire, on [_clock], in milliseconds.
  final Map<String, int> _expires = {};

  /// The keys and their values.
  final Map<String, String> data = {};

  /// The commands the server ran, each with the number of its connection.
  final List<(int, List<String>)> ran = [];

  /// The port the server listens on.
  int get port => _server.port;

  /// Stops running commands.
  void freeze() => _frozen = true;

  /// Runs the commands from now on and sends no reply: the replies are
  /// lost on their way.
  void mute() => _muted = true;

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
        final px = args.indexOf('PX');
        if (px == -1) {
          _expires.remove(args[1]);
        } else {
          _expires[args[1]] =
              _clock.elapsedMilliseconds + int.parse(args[px + 1]);
        }
        return 'OK';
      case 'GET':
        return _Bulk(data[args[1]]);
      case 'DEL':
        return args.skip(1).where((key) => data.remove(key) != null).length;
      case 'EVALSHA':
        return const _Error('NOSCRIPT No matching script.');
      case 'EVAL':
        // The release of a lock: delete the key if the owner holds it;
        // with two more arguments (the release behind a SET), only when
        // its time to live is within that many milliseconds below the
        // first one, as the script of the store says.
        if (data[args[3]] != args[4]) {
          return 0;
        }
        if (args.length > 5) {
          final ttl = int.parse(args[5]);
          final expires = _expires[args[3]];
          final left = expires == null
              ? -1
              : expires - _clock.elapsedMilliseconds;
          if (left < 0 || left > ttl || left < ttl - int.parse(args[6])) {
            return 0;
          }
        }
        data.remove(args[3]);
        _expires.remove(args[3]);
        return 1;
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
      if (server._muted) {
        continue;
      }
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
