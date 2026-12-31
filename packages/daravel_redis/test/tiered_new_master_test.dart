import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// The masters whose writes `CACHE_STORE=tiered` is told of.
void main() {
  test('a master that joins the cluster later is tracked too', () async {
    final first = await FakeRedis.listen();
    final second = await FakeRedis.listen();
    addTearDown(first.stop);
    addTearDown(second.stop);
    var grown = false;
    String range(int from, int to, FakeRedis at) =>
        '*3\r\n:$from\r\n:$to\r\n*2\r\n\$9\r\n127.0.0.1\r\n:${at.port}';
    String? answer(List<String> args, int _) => switch (args.first) {
      'CLUSTER' when grown =>
        '*2\r\n${range(0, 8191, first)}\r\n${range(8192, 16383, second)}',
      'CLUSTER' => '*1\r\n${range(0, 16383, first)}',
      'HELLO' => '*0',
      'CLIENT' => '+OK',
      _ => null,
    };
    first.answer = answer;
    second.answer = answer;
    final client = RedisClient(
      RedisConnectionConfig.fromUrl('redis+cluster://127.0.0.1:${first.port}'),
    );
    addTearDown(client.close);
    var resets = 0;
    final tracker = RedisInvalidations(
      client,
      prefix: 'tiered:',
      onInvalidate: (_) {},
      onReset: () => resets++,
    )..start();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(tracker.live, isTrue);
    expect(first.commands, contains('CLIENT'));
    expect(resets, 1);

    // Nothing else asks this client for anything.
    grown = true;
    final watch = Stopwatch()..start();
    while (!second.commands.contains('CLIENT') &&
        watch.elapsed < const Duration(seconds: 8)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(second.commands, contains('CLIENT'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(tracker.live, isTrue);
    // What was read from the new one before is not trusted.
    expect(resets, 3);
    // Once is enough: the masters it has are not tracked anew.
    final tracked = first.commands.where((c) => c == 'CLIENT').length;
    await Future<void>.delayed(const Duration(milliseconds: 5500));
    expect(first.commands.where((c) => c == 'CLIENT'), hasLength(tracked));
  });
}
