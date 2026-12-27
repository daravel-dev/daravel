import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// Pipelines with MULTI, WATCH or SELECT run on at most eight connections of
/// a client; the others wait in line for one, and no place is ever lost.
void main() {
  late FakeRedis redis;
  late RedisClient client;
  late _Transactions server;

  RedisClient connect(Duration commandTimeout) {
    final client = RedisClient(
      RedisConnectionConfig(port: redis.port, commandTimeout: commandTimeout),
    );
    addTearDown(client.close);
    return client;
  }

  setUp(() async {
    redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    server = _Transactions(redis);
    client = connect(const Duration(seconds: 10));
  });

  Future<List<Object?>> transaction(RedisClient client, String text) =>
      client.pipeline([
        ['MULTI'],
        ['ECHO', text],
        ['EXEC'],
      ]);
  Matcher answers(String text) => equals([
    'OK',
    'QUEUED',
    [text],
  ]);
  Matcher failsWith(String text) => throwsA(
    isA<RedisConnectionException>().having(
      (error) => error.message,
      'message',
      contains(text),
    ),
  );

  /// That eight run beside each other again, and not nine.
  Future<void> expectAllFree(RedisClient client) async {
    server.hold();
    final sent = [for (var i = 0; i < 9; i++) transaction(client, 'free$i')];
    await _until(() => server.held.length == 8);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.held, hasLength(8));
    expect({for (final (connection, _) in server.held) connection}.length, 8);
    server.release();
    for (final (i, replies) in sent.indexed) {
      expect(await replies.timeout(_bound), answers('free$i'));
    }
  }

  test('500 at once open eight connections, and each has its answer', () async {
    final sent = [for (var i = 0; i < 500; i++) transaction(client, 't$i')];
    for (final (i, replies) in sent.indexed) {
      expect(await replies, answers('t$i'));
    }
    expect(redis.connections, 8);
  });

  test('500 that select a database share them too, and leave them in their '
      'own', () async {
    final sent = [
      for (var i = 0; i < 500; i++)
        client.pipeline([
          if (i.isEven) ['SELECT', '3'],
          ['DATABASE'],
          if (i.isOdd) ['WATCH', 'k'],
        ]),
    ];
    for (final (i, replies) in sent.indexed) {
      expect((await replies)[i.isEven ? 1 : 0], i.isEven ? '3' : '0');
    }
    expect(redis.connections, 8);
  });

  test('a transaction that was not ended is not left to the next', () async {
    expect(
      await client.pipeline([
        ['MULTI'],
        ['ECHO', 'lost'],
      ]),
      ['OK', 'QUEUED'],
    );
    expect(await transaction(client, 'next'), answers('next'));
    // As little as one that Redis did not end.
    expect(
      await client.pipeline([
        ['MULTI'],
        ['EXEC', 'nonsense'],
      ]),
      ['OK', isA<RedisCommandException>()],
    );
    expect(await transaction(client, 'last'), answers('last'));
  });

  test('those that wait go in the order they came, before one that comes '
      'later', () async {
    server.hold();
    final sent = [for (var i = 0; i < 12; i++) transaction(client, 't$i')];
    await _until(() => server.held.length == 8);
    final late = <Future<List<Object?>>>[];
    for (var i = 8; i < 12; i++) {
      server.releaseFirst();
      // Asks at the moment at which a place becomes free, and after it.
      late.add(transaction(client, 'late$i'));
      await _until(() => server.held.length == 8);
      expect(server.held.last.$2, 't$i');
    }
    server.release();
    expect(await Future.wait(sent), [
      for (var i = 0; i < 12; i++) answers('t$i'),
    ]);
    await Future.wait(late);
    expect(server.seen.skip(12), ['late8', 'late9', 'late10', 'late11']);
    expect(redis.connections, 8);
  });

  group('The wait counts as time the command takes', () {
    test('past it the caller is told that nothing was sent', () async {
      final client = connect(const Duration(milliseconds: 300));
      server.hold();
      final sent = [for (var i = 0; i < 12; i++) transaction(client, 't$i')];
      final watch = Stopwatch()..start();
      await Future.wait([
        for (final (i, replies) in sent.indexed)
          expectLater(
            replies,
            failsWith(
              i < 8
                  ? 'EXEC timed out after 300ms.'
                  : 'MULTI timed out after 300ms: 8 pipelines with a '
                        'connection of their own were under way, and nothing '
                        'was sent.',
            ),
          ),
      ]);
      expect(watch.elapsedMilliseconds, inInclusiveRange(290, 1500));
      expect(server.seen, hasLength(8));
      server.release();
      await expectAllFree(client);
    });

    test('and what is left of it is for the command', () async {
      const limit = Duration(milliseconds: 900);
      const inLine = Duration(milliseconds: 200);
      final client = connect(limit);
      server.hold();
      final watch = Stopwatch()..start();
      final sent = [for (var i = 0; i < 8; i++) transaction(client, 't$i')];
      final last = transaction(client, 'last');
      final failed = expectLater(
        last,
        failsWith('EXEC timed out after 900ms.'),
      ).then((_) => watch.elapsedMilliseconds);
      // Were all of the time for the command, it would fail after this. When
      // this machine halts both are late, and the client looks once more
      // before it gives up.
      final after = Future<void>.delayed(limit + inLine ~/ 2)
          .then((_) => Future<void>.delayed(const Duration(milliseconds: 20)))
          .then((_) => watch.elapsedMilliseconds);
      await _until(() => server.held.length == 8);
      await Future<void>.delayed(inLine);
      for (var i = 0; i < 8; i++) {
        server.releaseFirst();
      }
      await Future.wait(sent);
      expect(await failed, inInclusiveRange(890, await after));
      expect(server.seen.last, 'last');
    });

    test('it has no end when commands have none', () async {
      final client = connect(Duration.zero);
      server.hold();
      final sent = [for (var i = 0; i < 9; i++) transaction(client, 't$i')];
      await _until(() => server.held.length == 8);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      server.release();
      expect(await sent.last, answers('t8'));
    });
  });

  test('a pipeline that blocks takes no place, and needs none', () async {
    final answer = redis.answer!;
    final blocked = <int>[];
    redis.answer = (args, connection) {
      if (args.first == 'BLPOP') {
        blocked.add(connection);
        return FakeRedis.later;
      }
      return answer(args, connection);
    };
    final blocking = [
      for (var i = 0; i < 9; i++) client.command(['BLPOP', 'k', '0']),
    ];
    await _until(() => blocked.length == 9);
    await expectAllFree(client);

    server.hold();
    final sent = [for (var i = 0; i < 9; i++) transaction(client, 't$i')];
    await _until(() => server.held.length == 8);
    blocking.add(client.command(['BLPOP', 'k', '0']));
    await _until(() => blocked.length == 10);
    for (final connection in blocked) {
      redis.say(connection, ['+popped']);
    }
    expect(await Future.wait(blocking), List.filled(10, 'popped'));
    server.release();
    await Future.wait(sent);
  });

  test('close() ends the line, and those under way', () async {
    server.hold();
    final sent = [for (var i = 0; i < 20; i++) transaction(client, 't$i')];
    final ended = [
      for (final replies in sent)
        expectLater(replies.timeout(_bound), failsWith('closed')),
    ];
    await _until(() => server.held.length == 8);
    await client.close();
    await Future.wait(ended);
    await expectLater(transaction(client, 'after'), failsWith('closed'));
    expect(redis.connections, 8);
    expect(server.seen, hasLength(8));
  });

  test('a connection that is refused gives its place back', () async {
    // Windows takes two seconds to say that nobody listens, and three times
    // eight are refused here.
    final client = connect(const Duration(seconds: 30));
    await client.command(['PING']);
    await redis.stop();
    final sent = [for (var i = 0; i < 24; i++) transaction(client, 't$i')];
    await Future.wait([
      for (final replies in sent)
        expectLater(
          replies.timeout(const Duration(seconds: 25)),
          failsWith('Cannot connect'),
        ),
    ]);
    await redis.start();
    await expectAllFree(client);
  });

  for (var seed = 1; seed <= 4; seed++) {
    for (final closes in [false, true]) {
      test(
        'a storm loses no place (seed $seed${closes ? ', closed' : ''})',
        () async {
          final random = Random(seed);
          final client = connect(const Duration(milliseconds: 150));
          final sent = <Future<void>>[];
          var right = 0;
          var failed = 0;
          for (var step = 0; step < 40; step++) {
            switch (random.nextInt(8)) {
              case 0:
                await redis.stop();
              case 1:
                redis.mode = FakeRedisMode.dropping;
              case 2:
                redis.mode = FakeRedisMode.silent;
              case 3:
                server.hold();
              case 4:
                server.release();
              default:
                await redis.stop();
                redis.mode = FakeRedisMode.up;
                await redis.start();
            }
            for (var n = random.nextInt(14); n > 0; n--) {
              final text = 's$step.$n';
              sent.add(
                transaction(client, text).then(
                  (replies) {
                    expect(replies, answers(text));
                    right++;
                  },
                  onError: (Object error) {
                    expect(error, isA<RedisConnectionException>());
                    failed++;
                  },
                ),
              );
            }
            if (closes && step == 25) {
              unawaited(client.close());
            }
            await Future<void>.delayed(
              Duration(milliseconds: random.nextInt(25)),
            );
          }
          await redis.stop();
          redis.mode = FakeRedisMode.up;
          await redis.start();
          server.release();
          await Future.wait(sent).timeout(const Duration(seconds: 10));
          if (!closes || !Platform.isWindows) {
            // There a refused connection keeps its place for two seconds, which
            // may be all the time until the client is closed.
            expect(right, greaterThan(0));
          }
          expect(failed, greaterThan(0));
          // A connection that the server has ended is known when the event loop
          // comes round, and until then it is lent out once more.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (closes) {
            expect(client.stats['dedicated'], 0);
          } else {
            await expectAllFree(client);
          }
        },
      );
    }
  }

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  test(
    'against Redis: 500 at once are eight clients there, each with its '
    'answer',
    () async {
      final config = RedisConnectionConfig.fromUrl(url!);
      final client = RedisClient(config);
      final watcher = RedisClient(config);
      addTearDown(client.close);
      addTearDown(watcher.close);
      final key = 'test_${Random().nextInt(1 << 32)}_n';
      addTearDown(() => watcher.del([key]));
      // Only those that come from here. A container asks its server for its
      // health every few seconds, each time as a client of its own.
      String hostOf(String client) =>
          RegExp(r' addr=(\S*):\d+ ').firstMatch(client)![1]!;
      final here = hostOf(
        (await watcher.command(['CLIENT', 'INFO']))! as String,
      );
      Future<Set<String>> clients() async => {
        for (final line in LineSplitter.split(
          (await watcher.command(['CLIENT', 'LIST']))! as String,
        ))
          if (hostOf(line) == here) line.split(' ').first,
      };
      final before = await clients();
      var most = 0;
      var done = false;
      final watching = () async {
        while (!done) {
          most = max(most, (await clients()).difference(before).length);
        }
      }();
      final replies = await Future.wait([
        for (var i = 0; i < 500; i++)
          client.pipeline([
            if (i % 3 == 1) ['WATCH', '${key}_other'],
            if (i % 3 == 2) ['SELECT', '0'],
            if (i % 3 == 2) ['SELECT', '${config.database}'],
            ['MULTI'],
            ['INCR', key],
            ['ECHO', 't$i'],
            ['EXEC'],
          ]),
      ]);
      done = true;
      await watching;
      expect(
        [for (final r in replies) (r.last! as List)[1]],
        [for (var i = 0; i < 500; i++) 't$i'],
      );
      // First come, first served: but eight at a time.
      expect(
        {for (final r in replies) (r.last! as List)[0]},
        {for (var i = 1; i <= 500; i++) i},
      );
      expect(most, inInclusiveRange(1, 8));
      expect(client.stats['connects'], 8);
    },
    tags: ['integration'],
    skip: url == null || url.isEmpty,
  );
}

const Duration _bound = Duration(seconds: 5);

Future<void> _until(bool Function() met) async {
  final watch = Stopwatch()..start();
  while (!met()) {
    if (watch.elapsed > _bound) {
      fail('It did not happen within five seconds.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

/// Teaches a [FakeRedis] transactions of `ECHO`, databases, and to put off
/// the answer of an `EXEC`.
final class _Transactions {
  _Transactions(this._redis) {
    _redis.answer = _answer;
  }

  final FakeRedis _redis;
  final Map<int, List<String>> _queued = {};
  final Map<int, String> _database = {};
  bool _holding = false;

  /// The connection and the first text of each `EXEC` not answered yet.
  final List<(int, String)> held = [];

  /// The first text of each transaction that came to its `EXEC`.
  final List<String> seen = [];
  final Map<int, String> _reply = {};

  void hold() => _holding = true;

  void release() {
    _holding = false;
    while (held.isNotEmpty) {
      releaseFirst();
    }
  }

  void releaseFirst() {
    final (connection, _) = held.removeAt(0);
    _redis.say(connection, [_reply.remove(connection)!]);
  }

  String? _answer(List<String> args, int connection) {
    final reply = _answerNow(args, connection);
    if (_reply[connection] case final before? when reply != FakeRedis.later) {
      // Replies come in the order of the commands: behind the one put off.
      _reply[connection] = '$before\r\n$reply';
      return FakeRedis.later;
    }
    return reply;
  }

  String? _answerNow(List<String> args, int connection) {
    final queued = _queued[connection];
    final name = args.first;
    if (name == 'EXEC' && queued != null) {
      if (args.length > 1) {
        return '-ERR wrong number of arguments';
      }
      _queued.remove(connection);
      final reply = [
        '*${queued.length}',
        for (final text in queued) '\$${text.length}\r\n$text',
      ].join('\r\n');
      seen.add(queued.firstOrNull ?? '');
      if (!_holding) {
        return reply;
      }
      held.add((connection, seen.last));
      _reply[connection] = reply;
      return FakeRedis.later;
    }
    if (queued != null) {
      queued.add(args.last);
      return '+QUEUED';
    }
    switch (name) {
      case 'MULTI':
        _queued[connection] = [];
        return '+OK';
      case 'SELECT':
        _database[connection] = args[1];
        return '+OK';
      case 'DATABASE':
        return '+${_database[connection] ?? '0'}';
      case 'WATCH' || 'UNWATCH':
        return '+OK';
    }
    return null;
  }
}
