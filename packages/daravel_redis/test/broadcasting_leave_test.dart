import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A connection that ended while Redis was away for a moment: nobody else
/// drops what it left, for as long as its server lives.
void main() {
  late FakeRedis redis;
  late RedisClient client;
  late RedisChannelState state;

  /// The sockets on the channel, as Redis has them.
  final there = <String>{};

  /// How many scripts that drop a connection fail yet.
  var failing = 0;
  var dropped = 0;

  setUp(() async {
    there.clear();
    failing = dropped = 0;
    redis = await FakeRedis.listen();
    redis.answer = (args, _) {
      switch (args) {
        case ['HSET', _, final socket, _]:
          there.add(socket);
          return ':1';
        case ['EVALSHA', ...]:
          return '-NOSCRIPT No matching script.';
        case ['EVAL', final script, final keys, ...final rest]:
          if (!script.contains('HDEL')) {
            return ':1'; // the heartbeat
          }
          dropped++;
          if (failing > 0) {
            failing--;
            return '-ERR away';
          }
          there.remove(rest[int.parse(keys) + 1]);
          return '*1\r\n:${there.isEmpty ? 0 : 1}';
        case ['SMEMBERS', ...]:
          return '*0';
        case ['HGET', ...]:
          return r'$-1';
        case ['INCR' || 'SADD', ...]:
          return ':1';
      }
      return null;
    };
    client = RedisClient(RedisConnectionConfig.fromUrl(redis.url));
    state = RedisChannelState(client, server: 'a');
    await state.beat();
  });

  tearDown(() async {
    await client.close();
    await redis.stop();
  });

  Future<Object?> join(String socket) =>
      state.call('join', {'channel': 'news', 'socket': socket});
  Future<Object?> leave(String socket) =>
      state.call('leave', {'channel': 'news', 'socket': socket});

  test('is gone with the next heartbeat', () async {
    await join('7.1');
    await join('8.1');
    failing = 3;
    await expectLater(leave('7.1'), throwsA(anything));
    await expectLater(leave('7.1'), throwsA(anything));
    await expectLater(state.beat(), throwsA(anything), reason: 'away still');
    expect(there, {'7.1', '8.1'});
    await state.beat();
    expect(there, {'8.1'});
    final once = dropped;
    await state.beat();
    expect(dropped, once);
  });

  test('stays when it subscribed again since', () async {
    await join('7.1');
    failing = 1;
    await expectLater(leave('7.1'), throwsA(anything));
    await join('7.1');
    await state.beat();
    expect(there, {'7.1'});
  });
}
