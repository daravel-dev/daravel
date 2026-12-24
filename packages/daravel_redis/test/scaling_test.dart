@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

// The framework's two-server broadcasting suite, through Redis Pub/Sub
// instead of the database. Not published (.pubignore): the import reaches
// into the workspace.
import '../../daravel/test/broadcasting/scaling_test.dart'
    show DyingServers, scalingTests;

void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test(
      'Redis scaling (skipped: DARAVEL_TEST_REDIS not set)',
      () {},
      skip: true,
    );
    return;
  }
  scalingTests(
    configure: (builder) => builder.withRedis(),
    env: {
      'REVERB_SCALING_DRIVER': 'redis',
      'REDIS_URL': url,
      'REDIS_PREFIX': 'scaling_${Random().nextInt(1 << 32)}_',
    },
    dying: const _RedisDyingServers(),
  );
}

final class _RedisDyingServers implements DyingServers {
  const _RedisDyingServers();

  @override
  Future<ChannelState> start(BroadcastRelay relay, String name) async {
    final own = (relay as RedisBroadcastRelay).state;
    final state = RedisChannelState(
      own.client,
      server: name,
      prefix: own.prefix,
    );
    await state.beat();
    return state;
  }

  @override
  Future<void> silence(BroadcastRelay relay, String name) async {
    final own = (relay as RedisBroadcastRelay).state;
    // As its expiry does.
    final keys = await own.client
        .scan(match: '${own.prefix}daravel:broadcast:server:$name*')
        .toList();
    expect(keys, hasLength(1));
    await own.client.del(keys);
  }

  @override
  Future<void> twoMinutes(BroadcastRelay relay) async {
    final state = (relay as RedisBroadcastRelay).state;
    for (var i = 0; i < 12; i++) {
      await state.beat();
    }
  }
}
