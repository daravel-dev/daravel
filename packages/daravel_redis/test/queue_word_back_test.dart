import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// The server ends a `BLPOP` a little later than the worker's own wait: a word
/// that comes in between is for a worker that waits, not for one at work.
void main() {
  test('a word that comes after the wait goes back to the list', () async {
    final redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    int? waiting;
    final back = <List<String>>[];
    redis.answer = (args, connection) {
      switch (args.first) {
        case 'ZRANGE':
          return '*0';
        case 'BLPOP':
          waiting = connection;
          return FakeRedis.later;
        case 'RPUSH':
          back.add(args);
          return ':1';
      }
      return null;
    };
    final client = RedisClient(RedisConnectionConfig(port: redis.port));
    addTearDown(client.close);
    final jobs = RedisQueue(client);
    addTearDown(jobs.stopWaiting);
    const list = 'daravel:queue:{default}:notify';
    void word() =>
        redis.say(waiting!, ['*2\r\n\$${list.length}\r\n$list\r\n\$1\r\n1']);

    await jobs.waitForWork(['default'], const Duration(milliseconds: 100));
    word();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(back, [
      ['RPUSH', list, '1'],
    ]);

    // One that somebody waits for is taken.
    final wait = jobs.waitForWork(['default'], const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    word();
    await wait.timeout(const Duration(seconds: 2));
    expect(back, hasLength(1));
  });
}
