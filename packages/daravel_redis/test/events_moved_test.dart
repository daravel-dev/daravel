import 'dart:async';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// The one connection that all listeners of a stream share, when the server
/// answers it with an error.
void main() {
  String bulk(String text) => '\$${text.length}\r\n$text';
  String entries(String key, String id) =>
      '*1\r\n*2\r\n${bulk(key)}\r\n*1\r\n*2\r\n${bulk(id)}\r\n*2\r\n'
      '${bulk('data')}\r\n${bulk('{"id":7}')}';

  Future<void> until(bool Function() met, String what) async {
    final watch = Stopwatch()..start();
    while (!met()) {
      if (watch.elapsed > const Duration(seconds: 8)) {
        fail('$what did not come');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  for (final error in ['MOVED', 'ASK', 'TRYAGAIN']) {
    test('events go on after $error, from the last one seen', () async {
      final first = await FakeRedis.listen();
      final second = await FakeRedis.listen();
      addTearDown(first.stop);
      addTearDown(second.stop);
      var master = first;
      var asked = 0;
      final from = <String>[];
      String slots() =>
          '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
          ':${master.port}';
      first.answer = (args, _) {
        switch (args.first) {
          case 'CLUSTER':
            return slots();
          case 'XREVRANGE':
            return '*0';
          case 'XREAD':
            if (asked++ == 0) {
              return entries('orders', '101-0');
            }
            master = second;
            return '-$error ${error == 'TRYAGAIN' ? 'Multiple keys request '
                      'during rehashing of slot' : '1 127.0.0.1:${second.port}'}';
        }
        return null;
      };
      second.answer = (args, _) {
        switch (args.first) {
          case 'CLUSTER':
            return slots();
          case 'XREAD':
            from.add(args.last);
            return from.length == 1
                ? entries('orders', '102-0')
                : FakeRedis.later;
        }
        return null;
      };
      final client = RedisClient(
        RedisConnectionConfig.fromUrl(
          'redis+cluster://127.0.0.1:${first.port}',
        ),
      );
      addTearDown(client.close);
      final got = <String?>[];
      final errors = <Object>[];
      final listening = RedisEventStream(
        client,
        'orders',
      ).listen().listen((event) => got.add(event.id), onError: errors.add);
      addTearDown(listening.cancel);
      await until(() => got.contains('102-0'), 'the event of the new master');
      expect(got, ['101-0', '102-0']);
      expect(from.first, '101-0');
      expect(errors, isEmpty);
    });
  }

  test(
    'while its slot is on the way, events come from the other master',
    () async {
      final first = await FakeRedis.listen();
      final second = await FakeRedis.listen();
      addTearDown(first.stop);
      addTearDown(second.stop);
      // The slot stays with the first until the last key has moved.
      var master = first;
      var asked = 0;
      final there = <String>[];
      String slots() =>
          '*1\r\n*3\r\n:0\r\n:16383\r\n*2\r\n\$9\r\n127.0.0.1\r\n'
          ':${master.port}';
      first.answer = (args, _) {
        switch (args.first) {
          case 'CLUSTER':
            return slots();
          case 'XREVRANGE':
            return '*0';
          case 'XREAD':
            if (asked++ == 0) {
              return entries('orders', '101-0');
            }
            return '-${master == first ? 'ASK' : 'MOVED'} 1 '
                '127.0.0.1:${second.port}';
        }
        return null;
      };
      second.answer = (args, _) {
        switch (args.first) {
          case 'CLUSTER':
            return slots();
          case 'ASKING':
            there.add('ASKING');
            return '+OK';
          case 'XREAD':
            final mayAsk = there.isNotEmpty && there.last == 'ASKING';
            if (master == first && !mayAsk) {
              return '-MOVED 1 127.0.0.1:${first.port}';
            }
            there.add(args.last);
            switch (args.last) {
              case '101-0':
                return entries('orders', '102-0');
              case '102-0':
                master = second;
                return entries('orders', '103-0');
              case '103-0':
                return entries('orders', '104-0');
            }
            return FakeRedis.later;
        }
        return null;
      };
      final client = RedisClient(
        RedisConnectionConfig.fromUrl(
          'redis+cluster://127.0.0.1:${first.port}',
        ),
      );
      addTearDown(client.close);
      final got = <String?>[];
      final errors = <Object>[];
      final listening = RedisEventStream(
        client,
        'orders',
      ).listen().listen((event) => got.add(event.id), onError: errors.add);
      addTearDown(listening.cancel);
      await until(() => got.contains('104-0'), 'the last event');
      expect(got, ['101-0', '102-0', '103-0', '104-0']);
      expect(there.take(5), ['ASKING', '101-0', 'ASKING', '102-0', '103-0']);
      expect(errors, isEmpty);
    },
  );

  test('an error that stays ends the stream, and a later listener starts '
      'anew', () async {
    final redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    var healthy = false;
    var asked = 0;
    redis.answer = (args, _) => switch (args.first) {
      'XREVRANGE' => '*0',
      'XREAD' when !healthy => '-WRONGTYPE Operation against a key',
      'XREAD' => asked++ == 0 ? entries('orders', '5-0') : FakeRedis.later,
      _ => null,
    };
    final client = RedisClient(RedisConnectionConfig(port: redis.port));
    addTearDown(client.close);
    final events = RedisEventStream(client, 'orders');
    final errors = <Object>[];
    final done = Completer<void>();
    final listening = events.listen().listen(
      (_) {},
      onError: errors.add,
      onDone: done.complete,
    );
    await done.future.timeout(const Duration(seconds: 5));
    expect(errors, [isA<RedisCommandException>()]);

    healthy = true;
    final got = <String?>[];
    final later = events.listen().listen((event) => got.add(event.id));
    // The end of the first is no end of the second.
    await listening.cancel();
    await until(() => got.contains('5-0'), 'the event of the later listener');
    await later.cancel();
  });
}
