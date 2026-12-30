import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A tag's list and a value in a cluster are on masters of their own, whose
/// answers come in any order: what is asked of the list behind the value has
/// to follow the value's answer.
void main() {
  for (final (name, together) in [('two masters', false), ('one', true)]) {
    group('the list and the value on $name:', () {
      late FakeRedis lists;
      late FakeRedis values;
      late RedisStore store;
      int? held;
      final onLists = <String>[];
      const score = '\$2\r\n-1';

      setUp(() async {
        held = null;
        onLists.clear();
        lists = await FakeRedis.listen();
        values = await FakeRedis.listen();
        addTearDown(lists.stop);
        addTearDown(values.stop);
        final prefix = together ? '{app}:' : 'app:';
        final list = redisHashSlot('${prefix}tag:products:entries');
        String range(int from, int to, FakeRedis at) =>
            '*3\r\n:$from\r\n:$to\r\n*2\r\n\$9\r\n127.0.0.1\r\n:${at.port}';
        final ranges = [
          if (list > 0) range(0, list - 1, values),
          range(list, list, lists),
          if (list < 16383) range(list + 1, 16383, values),
        ];
        String? answer(List<String> args, int connection) {
          switch (args.first) {
            case 'CLUSTER':
              return '*${ranges.length}\r\n${ranges.join('\r\n')}';
            case 'ZADD' || 'ZSCORE' || 'EVALSHA' || 'EVAL':
              onLists.add(args.first);
              if (args.first != 'ZSCORE') {
                return ':1';
              }
              return together ? FakeRedis.later : score;
            case 'SET' || 'INCRBY' || 'DECRBY':
              held = connection;
              return FakeRedis.later;
            case 'PTTL':
              return FakeRedis.later;
          }
          return null;
        }

        lists.answer = answer;
        values.answer = answer;
        final client = RedisClient(
          RedisConnectionConfig.fromUrl(
            'redis+cluster://127.0.0.1:${lists.port}',
          ),
        );
        addTearDown(client.close);
        store = RedisStore(client, prefix: prefix);
      });

      Future<void> untilHeld() async {
        for (var i = 0; held == null && i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // Time for what is sent beside it.
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }

      for (final (what, write, answers) in [
        ('forever', (RedisTaggedCacheStore s) => s.forever('k', 5), ['+OK']),
        (
          'put',
          (RedisTaggedCacheStore s) =>
              s.put('k', 5, ttl: const Duration(minutes: 1)),
          ['+OK'],
        ),
        (
          'increment',
          (RedisTaggedCacheStore s) => s.increment('k'),
          [':1', ':-1', if (together) score],
        ),
      ]) {
        test(what, () async {
          final written = write(
            store.tags(['products']) as RedisTaggedCacheStore,
          );
          await untilHeld();
          expect(onLists, hasLength(together ? 2 : 1), reason: '$onLists');
          (together ? lists : values).say(held!, answers);
          await written;
          expect(onLists, hasLength(2));
        });
      }
    });
  }
}
