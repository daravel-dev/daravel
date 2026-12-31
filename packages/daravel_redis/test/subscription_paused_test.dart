import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// `close` of a client does not wait for whoever listens to its messages.
void main() {
  test('a listener that is paused holds up neither cancel nor close', () async {
    final redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    redis.answer = (args, _) => args.first == 'SUBSCRIBE'
        ? '*3\r\n\$9\r\nsubscribe\r\n\$6\r\norders\r\n:1'
        : null;
    final client = RedisClient(RedisConnectionConfig(port: redis.port));
    final cancelled = client.subscribe(['orders']);
    final open = client.subscribe(['orders']);
    await cancelled.ready;
    await open.ready;
    final listeners = [
      cancelled.messages.listen((_) {})..pause(),
      open.messages.listen((_) {})..pause(),
      open.resumed.listen((_) {})..pause(),
    ];
    addTearDown(() async {
      for (final listener in listeners) {
        await listener.cancel();
      }
    });
    await cancelled.cancel().timeout(const Duration(seconds: 2));
    await client.close().timeout(const Duration(seconds: 2));
    expect(client.stats['subscriptions'], 0);

    // The end is still told to who goes on.
    final ended = listeners[1].asFuture<void>();
    listeners[1].resume();
    await ended.timeout(const Duration(seconds: 2));
  });
}
