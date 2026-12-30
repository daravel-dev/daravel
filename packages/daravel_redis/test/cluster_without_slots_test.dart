import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A node that knows no slots (it has not met its cluster yet, or has left
/// it) answers `CLUSTER SLOTS` with nothing: that is no cluster to work with.
void main() {
  late FakeRedis lost;
  late FakeRedis good;

  setUp(() async {
    lost = await FakeRedis.listen();
    good = await FakeRedis.listen();
    lost.answer = (args, _) => args.first == 'CLUSTER' ? '*0' : null;
    good.answer = (args, _) => switch (args.first) {
      'CLUSTER' =>
        '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n:${good.port}',
      'SCAN' => '*2\r\n\$1\r\n0\r\n*0',
      _ => null,
    };
  });
  tearDown(() async {
    await lost.stop();
    await good.stop();
  });

  RedisClient cluster(List<FakeRedis> seeds) {
    final client = RedisClient(
      RedisConnectionConfig.fromUrl(
        'redis+cluster://'
        '${[for (final seed in seeds) '127.0.0.1:${seed.port}'].join(',')}',
      ),
    );
    addTearDown(client.close);
    return client;
  }

  final unreachable = throwsA(isA<CacheUnreachableException>());

  test('a flush there fails, and does not say that it is done', () async {
    final store = RedisStore(cluster([lost]), flushPrefix: 'c_');
    await expectLater(store.flush(), unreachable);
    await expectLater(store.flushLocks(), unreachable);
    await expectLater(store.flushStaleTags(), unreachable);
    await expectLater(store.put('k', 1), unreachable);
  });

  test('another node of the cluster is asked', () async {
    final client = cluster([lost, good]);
    await client.set('k', 'v');
    expect(good['k'], 'v');
    await RedisStore(client).flush();
    expect(good.commands, contains('SCAN'));
  });

  test('a map that is known stays when a node forgets its own', () async {
    final client = cluster([good]) as RedisClusterClient;
    await client.set('k', 'v');
    good.answer = (args, _) => args.first == 'CLUSTER' ? '*0' : null;
    await expectLater(client.refresh(), unreachable);
    expect(await client.get('k'), 'v');
  });

  test('the cache of each isolate is not told of writes there', () async {
    final client = cluster([lost]);
    final tracker = RedisInvalidations(
      client,
      prefix: 'tiered:',
      onInvalidate: (_) {},
      onReset: () {},
    )..start();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tracker.live, isFalse);
  });
}
