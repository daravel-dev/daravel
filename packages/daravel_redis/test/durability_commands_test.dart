import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `WAIT` and `WAITAOF` ask about the writes of the connection they are sent
/// on: apart from the write, they confirm one that nobody has replicated.
void main() {
  late FakeRedis redis;
  late RedisClient client;

  setUp(() async {
    redis = await FakeRedis.listen();
    final wrote = <int>{};
    // As Redis: a replica that is behind has all of a connection that wrote
    // nothing.
    redis.answer = (args, connection) {
      switch (args.first.toUpperCase()) {
        case 'SET':
          wrote.add(connection);
        case 'WAIT':
          return wrote.contains(connection) ? ':0' : ':1';
        case 'WAITAOF':
          return wrote.contains(connection)
              ? '*2\r\n:0\r\n:0'
              : '*2\r\n:1\r\n:1';
        case 'CLUSTER':
          return '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
              ':${redis.port}';
      }
      return null;
    };
    client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
  });
  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  final refused = throwsA(
    isA<UnsupportedError>().having(
      (e) => e.message,
      'message',
      contains('dedicated('),
    ),
  );
  const asks = [
    ['WAIT', 1, 100],
    ['WAITAOF', 1, 0, 100],
    ['wait', 1, 0],
  ];

  test(
    'by itself it is refused, not answered for another connection',
    () async {
      await client.set('order:7', 'paid');
      for (final ask in asks) {
        await expectLater(client.command(ask), refused);
      }
    },
  );

  test('a pipeline that writes nothing before it is refused too', () async {
    await client.set('order:7', 'paid');
    for (final ask in asks) {
      await expectLater(client.pipeline([ask]), refused);
    }
  });

  test('behind the write in one pipeline it tells the truth', () async {
    final replies = await client.pipeline([
      ['SET', 'order:7', 'paid'],
      ['WAIT', 1, 100],
    ]);
    expect(replies, ['OK', 0]);
  });

  test('a cluster has no pipeline on one connection: refused', () async {
    final cluster = RedisClient(
      RedisConnectionConfig.fromUrl('redis+cluster://127.0.0.1:${redis.port}'),
    );
    addTearDown(cluster.close);
    for (final ask in asks) {
      await expectLater(cluster.command(ask), refused);
      await expectLater(
        cluster.pipeline([
          ['SET', 'order:7', 'paid'],
          ask,
        ]),
        refused,
      );
    }
  });
}
