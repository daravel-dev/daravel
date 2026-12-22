import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A Redis that answers, but says that it cannot serve now: it loads its
/// data set after a restart (`LOADING`), it is a replica (`READONLY`, and
/// `MASTERDOWN` when it serves no old data), its cluster is down
/// (`CLUSTERDOWN`). The same outage as a lost connection.
void main() {
  late FakeRedis redis;
  late RedisClient client;

  setUp(() async {
    redis = await FakeRedis.listen();
    client = RedisClient(
      RedisConnectionConfig(
        port: redis.port,
        commandTimeout: const Duration(seconds: 2),
      ),
    );
  });

  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  const replies = {
    'LOADING': '-LOADING Redis is loading the dataset in memory',
    'MASTERDOWN':
        '-MASTERDOWN Link with MASTER is down and '
        "replica-serve-stale-data is set to 'no'.",
    'CLUSTERDOWN': '-CLUSTERDOWN The cluster is down',
  };
  const readOnly = "-READONLY You can't write against a read only replica.";
  const reads = {'GET', 'MGET', 'PTTL', 'PING', 'SELECT', 'XREAD', 'HELLO'};

  /// Refuses what a replica refuses.
  String? replica(List<String> args, int _) =>
      reads.contains(args.first.toUpperCase()) ? null : readOnly;

  Matcher unavailable(String code) => throwsA(
    allOf(
      isA<CacheUnreachableException>(),
      isA<RedisCommandException>().having((e) => e.code, 'code', code),
    ),
  );

  Map<String, CacheRepository> caches() {
    final plain = RedisStore(client);
    final tiered = TieredStore(
      RedisStore(client, prefix: 'tiered:'),
      shared: plain,
    );
    return {
      'redis': CacheRepository(plain, prefix: 'p_'),
      'redis tags': CacheRepository(plain, prefix: 'p_').tags(['a']),
      'tiered': CacheRepository(tiered, prefix: 'p_'),
      'tiered tags': CacheRepository(tiered, prefix: 'p_').tags(['a']),
    };
  }

  for (final MapEntry(key: code, value: reply) in replies.entries) {
    test('$code: a read is a miss, remember and flexible compute, a strict '
        'read and a lock throw; then the values are there again', () async {
      final all = caches();
      for (final cache in all.values) {
        await cache.put('k', 'v');
      }
      redis.answer = (_, _) => reply;
      for (final MapEntry(key: name, value: cache) in all.entries) {
        expect(await cache.get<String>('k'), isNull, reason: name);
        expect(await cache.many(['k']), {'k': null}, reason: name);
        expect(
          await cache.remember('k', const Duration(minutes: 1), () => 'own'),
          'own',
          reason: name,
        );
        expect(
          await cache.flexible('f', (
            const Duration(minutes: 1),
            const Duration(minutes: 2),
          ), () => 'own'),
          'own',
          reason: name,
        );
        await expectLater(cache.getStrict<String>('k'), unavailable(code));
        await expectLater(cache.manyStrict(['k']), unavailable(code));
        await expectLater(cache.lock('l').get(), unavailable(code));
        await expectLater(cache.put('k', 'w'), unavailable(code));
      }
      redis.answer = null;
      for (final MapEntry(key: name, value: cache) in all.entries) {
        expect(await cache.get<String>('k'), 'v', reason: name);
      }
    });
  }

  test('a replica that stays one: reads are served, remember and flexible '
      'compute what is missing, a write and a lock throw', () async {
    final cache = caches()['redis']!;
    await cache.put('k', 'v');
    redis.answer = replica;
    expect(await cache.get<String>('k'), 'v');
    expect(await cache.remember('k', null, () => 'own'), 'v');
    expect(await cache.remember('none', null, () => 'own'), 'own');
    await expectLater(cache.put('k', 'w'), unavailable('READONLY'));
    await expectLater(cache.lock('l').get(), unavailable('READONLY'));
  });

  test('any other error reply is an error as before', () async {
    final cache = caches()['redis']!;
    redis.answer = (_, _) => '-WRONGTYPE Operation against a key';
    final refused = throwsA(
      allOf(
        isA<RedisCommandException>(),
        isNot(isA<CacheUnreachableException>()),
      ),
    );
    await expectLater(cache.get<String>('k'), refused);
    await expectLater(cache.remember('k', null, () => 'own'), refused);
  });

  group('a failover behind one address', () {
    test('the write goes to the new master, over a new connection, and the '
        'commands beside it get their replies', () async {
      await client.set('k', 'v');
      final before = redis.connections;
      // The connection stayed on the old master, which is a replica now.
      redis.answer = (args, connection) =>
          connection <= before ? replica(args, connection) : null;
      expect(
        await Future.wait([
          for (var i = 0; i < 5; i++) ...[
            client.set('k$i', '$i'),
            client.get('k'),
          ],
        ]),
        [
          for (var i = 0; i < 5; i++) ...[true, 'v'],
        ],
      );
      expect(
        [for (var i = 0; i < 5; i++) redis['k$i']],
        [for (var i = 0; i < 5; i++) '$i'],
      );
      expect(redis.connections, before + 1);
    });

    /// Leaves a connection on which [others] are sent while the reply that
    /// makes the client leave it is being read, and answers what is on its
    /// way there only afterwards, one reply at a time. Gives what they got.
    Future<List<Object?>> leaveWhile(
      int maxInFlight,
      List<Future<Object?>> Function(RedisClient client) others, {
      bool beside = true,
    }) async {
      final client = RedisClient(
        RedisConnectionConfig(port: redis.port, maxInFlight: maxInFlight),
      );
      addTearDown(client.close);
      await client.command(['PING']);
      final old = redis.connections;
      final waiting = <String>[];
      redis.answer = (args, connection) {
        if (connection > old) {
          return '+new';
        }
        waiting.add(args.first);
        return FakeRedis.later;
      };
      final sent = client.command(['GET', 'k']).then((_) => others(client));
      // A pipeline hears of its error later than a command would: the others
      // are under way by then.
      final refused = client.pipeline([
        ['SET', 'k', 'v'],
      ]);
      final first = beside
          ? client.command(['GET', 'k'])
          : Future<Object?>.value('old');
      final settled = Future.wait([
        first,
        sent.then<Object?>(Future.wait),
        refused.then<Object?>((_) => null, onError: (Object _) => null),
      ]);
      settled.ignore();
      while (waiting.length < (beside ? 3 : 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      redis.say(old, ['+old', readOnly]);
      waiting.removeRange(0, 2);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      while (waiting.isNotEmpty) {
        redis.say(old, [waiting.removeAt(0) == 'PING' ? '+PONG' : '+old']);
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      final [one, rest as List<Object?>, _] = await settled;
      return [one, ...rest];
    }

    test('a full connection that is left still gives its replies', () async {
      final got = await leaveWhile(
        4,
        (client) => [
          for (var i = 0; i < 3; i++) client.command(['GET', 'k']),
        ],
      );
      expect(got, ['old', 'old', 'old', 'old']);
    });

    for (final beside in [true, false]) {
      test('so does a command that was given it just before, '
          '${beside ? 'beside another' : 'the only one there'}', () async {
        final got = await leaveWhile(
          100,
          // One more in each of the next turns: before the connection is left,
          // as it is, and after.
          (client) {
            final answers = [for (var i = 0; i < 20; i++) Completer<Object?>()];
            void next(int i) {
              if (i < answers.length) {
                answers[i].complete(client.command(['GET', 'k']));
                scheduleMicrotask(() => next(i + 1));
              }
            }

            next(0);
            return [for (final answer in answers) answer.future];
          },
          beside: beside,
        );
        expect(got.skip(1), containsAll(['old', 'new']));
        expect(got, everyElement(anyOf('old', 'new')));
      });
    }

    test('a script of an older Redis, whose error names READONLY inside, '
        'too', () async {
      await client.set('l', 'me');
      final before = redis.connections;
      redis.answer = (args, connection) =>
          connection <= before && args.first.startsWith('EVAL')
          ? '-ERR Error running script (call to f_1f): @user_script:2: '
                '@user_script: 2: $readOnly'
          : null;
      expect(await RedisStore(client).releaseLock('l', 'me'), isTrue);
      expect(redis['l'], isNull);
    });

    test('a pipeline with a refused write is not sent again, and the next '
        'command connects anew', () async {
      await client.set('k', 'v');
      final before = redis.connections;
      redis.answer = (args, connection) =>
          connection <= before ? replica(args, connection) : null;
      final [got, set] = await client.pipeline([
        ['GET', 'k'],
        ['SET', 'k', 'w'],
      ]);
      expect(got, 'v');
      expect(set, isA<CacheUnreachableException>());
      expect(await client.set('k', 'w'), isTrue);
      expect(redis['k'], 'w');
    });

    test('a blocking command does not keep its connection', () async {
      redis.answer = (args, connection) =>
          connection <= 1 ? replica(args, connection) : '*-1';
      await expectLater(
        client.command(['BLPOP', 'q', '0.01']),
        unavailable('READONLY'),
      );
      expect(await client.command(['BLPOP', 'q', '0.01']), isNull);
    });

    test('a server that stays a replica is not dialled for every '
        'write', () async {
      redis.answer = replica;
      for (var i = 0; i < 20; i++) {
        await expectLater(client.set('k', 'v'), unavailable('READONLY'));
      }
      expect(redis.connections, lessThanOrEqualTo(3));
    });
  });

  test('LOADING keeps the connection: a new one would hear the same', () async {
    await client.set('k', 'v');
    final before = redis.connections;
    redis.answer = (_, _) => replies['LOADING'];
    for (var i = 0; i < 5; i++) {
      await expectLater(client.get('k'), unavailable('LOADING'));
    }
    expect(redis.connections, before);
  });

  test('tracking of the tiered store that meets LOADING starts later, and '
      'is not given up', () async {
    var loading = true;
    redis.answer = (args, _) => switch (args.first.toUpperCase()) {
      'HELLO' || 'CLIENT' => loading ? replies['LOADING'] : '+OK',
      _ => null,
    };
    final tiered = TieredStore(
      RedisStore(client, prefix: 'tiered:'),
      shared: RedisStore(client),
    );
    await tiered.get('k');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tiered.invalidations.unsupported, isNull);
    loading = false;
    for (var i = 0; i < 100 && !tiered.invalidations.live; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(tiered.invalidations.live, isTrue);
  });

  test('a reader of server-sent events goes on after LOADING', () async {
    String? xread = replies['LOADING'];
    redis.answer = (args, _) => switch (args.first.toUpperCase()) {
      'XREVRANGE' || 'XRANGE' => '*0',
      'XREAD' => xread,
      _ => null,
    };
    final events = RedisEventStream(client, 'sse');
    final got = Completer<SseEvent>();
    final subscription = events.listen().listen(
      got.complete,
      onError: got.completeError,
    );
    addTearDown(subscription.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    xread =
        '*1\r\n*2\r\n\$3\r\nsse\r\n*1\r\n*2\r\n\$3\r\n1-0\r\n'
        '*2\r\n\$4\r\ndata\r\n\$2\r\nhi';
    await got.future.timeout(const Duration(seconds: 3));
  });

  group('a cluster', () {
    late RedisClient cluster;
    var slots = '*0';
    setUp(() {
      slots = '*0';
      redis.answer = (args, _) =>
          args.first.toUpperCase() == 'CLUSTER' ? slots : null;
      cluster = RedisClient(
        RedisConnectionConfig.fromUrl(
          'redis+cluster://127.0.0.1:${redis.port}',
        ),
      );
      addTearDown(cluster.close);
    });
    String serving() =>
        '*1\r\n*3\r\n:0\r\n:16383\r\n'
        '*2\r\n\$9\r\n127.0.0.1\r\n:${redis.port}';

    test('without a master for a slot is down, for a command without a key '
        'too, and both work once it has one', () async {
      await expectLater(cluster.get('k'), unavailable('CLUSTERDOWN'));
      await expectLater(cluster.command(['PING']), unavailable('CLUSTERDOWN'));
      slots = serving();
      expect(await cluster.command(['PING']), 'PONG');
      expect(await cluster.set('k', 'v'), isTrue);
    });

    test('that answers CLUSTERDOWN has its slot map read again', () async {
      slots = serving();
      expect(await cluster.set('k', 'v'), isTrue);
      final reads = cluster.stats['slot_map_reads']! as int;
      redis.answer = (args, _) => switch (args.first.toUpperCase()) {
        'CLUSTER' => slots,
        _ => replies['CLUSTERDOWN'],
      };
      await expectLater(cluster.get('k'), unavailable('CLUSTERDOWN'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(cluster.stats['slot_map_reads'], reads + 1);
    });
  });
}
