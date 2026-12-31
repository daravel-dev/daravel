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

  /// A channel whose connections cannot be dropped, as with a node of a
  /// cluster that is away.
  String? stuck;

  /// Whether connections cannot be written, or nothing published.
  var noWrites = false;
  var noPublish = false;

  /// The user's other connections are on a server that is silent.
  var othersSilent = false;
  final published = <String>[];

  setUp(() async {
    stuck = null;
    noWrites = noPublish = othersSilent = false;
    published.clear();
    there.clear();
    failing = dropped = 0;
    redis = await FakeRedis.listen();
    redis.answer = (args, _) {
      switch (args) {
        case ['HSET', _, final socket, _]:
          if (noWrites) {
            return '-ERR away';
          }
          there.add(socket);
          return ':1';
        case ['HGETALL', ...]:
          return '*0';
        case ['MGET', ...final names]:
          return '*${names.length}${'\r\n\$-1' * names.length}';
        case ['PUBLISH', _, final message]:
          if (noPublish) {
            return '-ERR away';
          }
          published.add(message);
          return ':1';
        case ['EVALSHA', ...]:
          return '-NOSCRIPT No matching script.';
        case ['EVAL', final script, final keys, ...final rest]:
          if (rest.contains('presence-room') && !script.contains('HDEL')) {
            return '*2\r\n:1\r\n*0'; // a join, told
          }
          if (!script.contains('HDEL')) {
            return ':1'; // the heartbeat
          }
          dropped++;
          final channel = rest[int.parse(keys)];
          if (channel == stuck) {
            return "-ERR away";
          }
          if (failing > 0) {
            failing--;
            return '-ERR away';
          }
          there.remove(rest[int.parse(keys) + 1]);
          if (othersSilent) {
            return '*2\r\n:1\r\n\$3\r\n"x"';
          }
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

  test('is gone too when it could not subscribe again', () async {
    await join('7.1');
    failing = 1;
    await expectLater(leave('7.1'), throwsA(anything));
    noWrites = true;
    await expectLater(join('7.1'), throwsA(anything));
    noWrites = false;
    await state.beat();
    expect(there, isEmpty);
  });

  test('is gone while that of another channel cannot be dropped', () async {
    await state.call('join', {'channel': 'stuck', 'socket': '6.1'});
    await join('7.1');
    stuck = 'stuck';
    failing = 1;
    await expectLater(leave('7.1'), throwsA(anything));
    await expectLater(
      state.call('leave', {'channel': 'stuck', 'socket': '6.1'}),
      throwsA(anything),
    );
    // In front of the other one.
    await join('7.1');
    failing = 1;
    await expectLater(leave('7.1'), throwsA(anything));
    failing = 0;
    await expectLater(state.beat(), throwsA(anything));
    expect(there, {'6.1'});
    stuck = null;
    await state.beat();
    expect(there, isEmpty);
  });

  test('is told of once Redis takes the message', () async {
    await state.call('join', {
      'channel': 'presence-room',
      'socket': '7.1',
      'user_id': '7',
    });
    failing = 1;
    await expectLater(
      state.call('leave', {'channel': 'presence-room', 'socket': '7.1'}),
      throwsA(anything),
    );
    failing = 0;
    othersSilent = noPublish = true;
    await expectLater(state.beat(), throwsA(anything));
    noPublish = false;
    await state.beat();
    expect(published.single, contains('member_removed'));
    await state.beat();
    expect(published, hasLength(1));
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
