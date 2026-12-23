import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A cluster finds the slot of a key, and splits a command over several of
/// them, by the bytes that are sent.
void main() {
  late FakeRedis even;
  late FakeRedis odd;
  late RedisClusterClient client;
  late List<(int, List<String>)> heard;

  String slots() {
    // Slot by slot, so that nearly any two keys are on two servers.
    final ranges = [
      for (var slot = 0; slot < 16384; slot++)
        '*3\r\n:$slot\r\n:$slot\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
            ':${slot.isEven ? even.port : odd.port}\r\n',
    ];
    return '*16384\r\n${ranges.join()}'.trimRight();
  }

  setUp(() async {
    heard = [];
    even = await FakeRedis.listen();
    odd = await FakeRedis.listen();
    for (final (parity, server) in [even, odd].indexed) {
      server.answer = (args, _) {
        if (args.first == 'CLUSTER') {
          return slots();
        }
        heard.add((parity, args));
        return null;
      };
    }
    client = RedisClusterClient(
      RedisConnectionConfig(
        mode: RedisMode.cluster,
        nodes: [(host: '127.0.0.1', port: even.port)],
      ),
    );
  });
  tearDown(() async {
    await client.close();
    await even.stop();
    await odd.stop();
  });

  /// Whether each command heard is where the slots of its keys are.
  void expectAtHome() {
    for (final (parity, args) in heard) {
      for (final key in args.skip(1)) {
        final slot = redisHashSlot(utf8.decode(latin1.encode(key)));
        expect(slot % 2, parity, reason: '$key of $args');
      }
    }
  }

  for (final (name, a) in <(String, List<int>)>[
    ('a list', [0x61]),
    ('typed bytes', Uint8List.fromList([0x61])),
  ]) {
    test('DEL splits a key given as $name', () async {
      expect(await client.command(['DEL', a, 'b', 'd']), 0);
      expect({for (final (_, args) in heard) ...args.skip(1)}, {'a', 'b', 'd'});
      expect(heard.length, greaterThan(1));
      expectAtHome();
    });

    test('MGET gives the value of a key given as $name in its place', () async {
      for (final key in ['a', 'b']) {
        await client.command(['SET', key, 'of $key']);
      }
      expect(await client.command(['MGET', 'b', a, 'none']), [
        'of b',
        'of a',
        null,
      ]);
    });

    test('a single key given as $name goes to its server', () async {
      await client.command(['GET', a]);
      expect(heard.single.$2, ['GET', 'a']);
      expectAtHome();
    });
  }

  test('keys that are no text at all, and null, which is sent empty', () async {
    // 0xE9 alone is no UTF-8: its slot is that of the byte.
    final byte = Uint8List.fromList([0xE9]);
    await client.command(['DEL', byte, 'b']);
    // CRC16 (XMODEM) of that one byte.
    var crc = 0xE9 << 8;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : crc << 1;
    }
    final (parity, _) = heard.firstWhere((h) => h.$2.contains('\xE9'));
    expect(parity, (crc & 0x3fff) % 2);

    heard.clear();
    await client.command(['GET', null]);
    expect(heard.single.$1, redisHashSlot('') % 2);
    expect(heard.single.$2, ['GET', '']);
  });

  test('a command whose name is bytes is known by it', () async {
    expect(await client.command([utf8.encode('del'), 'a', 'b', 'd']), 0);
    expect({for (final (_, args) in heard) ...args.skip(1)}, {'a', 'b', 'd'});
    expectAtHome();
  });

  test('a pop that waits on several keys has them behind its timeout and '
      'their number', () {
    expect(RedisClusterClient.keysOf(['BLMPOP', '0.5', 2, 'a', 'b', 'LEFT']), [
      'a',
      'b',
    ]);
    expect(
      RedisClusterClient.keysOf(['bzmpop', 1, '1', 'z', 'MIN', 'COUNT', 2]),
      ['z'],
    );
    // Nonsense is for the server to refuse.
    expect(RedisClusterClient.keysOf(['BLMPOP', '1']), isEmpty);
    expect(RedisClusterClient.keysOf(['BLMPOP', '1', 'x', 'a']), isEmpty);
    expect(RedisClusterClient.keysOf(['BLMPOP', '1', '9', 'a']), ['a']);
  });

  for (final name in ['BLMPOP', 'BZMPOP']) {
    test('$name goes to the server of its key at once', () async {
      for (final key in ['a', 'b', 'c', 'd']) {
        await client
            .command([name, '0.1', 1, key, 'LEFT'])
            .then((_) {}, onError: (Object _) {});
        expect(heard.single.$1, redisHashSlot(key) % 2, reason: key);
        heard.clear();
      }
    });
  }

  test('keysOf gives the keys as text', () {
    expect(
      RedisClusterClient.keysOf([
        'DEL',
        [0x61],
        'b',
        7,
      ]),
      ['a', 'b', '7'],
    );
    expect(
      RedisClusterClient.keysOf(['EVAL', 'return 1', '2', 'a', 'b', 'c']),
      ['a', 'b'],
    );
    expect(
      RedisClusterClient.keysOf(['XREAD', 'STREAMS', 's', 't', '0', '0']),
      ['s', 't'],
    );
    expect(RedisClusterClient.keysOf(['MSET', 'a', '1', 'b', '2']), ['a', 'b']);
    expect(RedisClusterClient.keysOf(['PING']), isEmpty);
  });
}
