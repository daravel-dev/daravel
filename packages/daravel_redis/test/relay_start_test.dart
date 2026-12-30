@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Starts of one relay beside each other, and a close meanwhile.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('relays (skipped: DARAVEL_TEST_REDIS not set)', () {}, skip: true);
    return;
  }
  late String prefix;
  late RedisClient client;
  RedisBroadcastRelay relay(String server) => RedisBroadcastRelay(
    client,
    state: RedisChannelState(client, server: server, prefix: prefix),
    prefix: prefix,
  );
  setUp(() {
    prefix = 'test_${Random().nextInt(1 << 32)}_';
    client = RedisClient(RedisConnectionConfig.fromUrl(url));
  });
  tearDown(() async {
    final keys = await client.scan(match: '$prefix*').toList();
    if (keys.isNotEmpty) {
      await client.del(keys);
    }
    await client.close();
  });

  test('two starts at once are one subscription, and each frame comes '
      'once', () async {
    final here = relay('A');
    final got = <String>[];
    void deliver(String channel, String frame) => got.add(frame);
    await Future.wait([here.start(deliver), here.start(deliver)]);
    expect(client.stats['subscriptions'], 1);
    await relay('B').send('orders', 'hello');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(got, ['hello']);
    await here.close();
    expect(client.stats['subscriptions'], 0);
    // It starts again after that.
    await here.start(deliver);
    expect(client.stats['subscriptions'], 1);
    await here.close();
  });

  test('a close while it starts leaves nothing behind', () async {
    final here = relay('A');
    final starting = here.start((_, _) {});
    final ended = expectLater(
      starting,
      throwsA(isA<RedisConnectionException>()),
    );
    await here.close();
    await ended;
    expect(client.stats['subscriptions'], 0);
    // Nor a heartbeat of a server that is none.
    expect(await client.scan(match: '$prefix*').toList(), isEmpty);
  });
}
