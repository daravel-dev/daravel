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

  test('also while somebody waits for a queue on another master', () async {
    final redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    final waiting = <String, int>{};
    final back = <List<String>>[];
    redis.answer = (args, connection) {
      switch (args.first) {
        case 'CLUSTER':
          return '*1\r\n*3\r\n:0\r\n:16383\r\n'
              '*2\r\n\$9\r\n127.0.0.1\r\n:${redis.port}';
        case 'ZRANGE':
          return '*0';
        case 'BLPOP':
          waiting[args[1]] = connection;
          return FakeRedis.later;
        case 'RPUSH':
          back.add(args);
          return ':1';
      }
      return null;
    };
    final client = RedisClient(
      RedisConnectionConfig.fromUrl('redis+cluster://127.0.0.1:${redis.port}'),
    );
    addTearDown(client.close);
    final jobs = RedisQueue(client);
    addTearDown(jobs.stopWaiting);

    final other = jobs.waitForWork(['mails'], const Duration(seconds: 5));
    await jobs.waitForWork(['default'], const Duration(milliseconds: 100));
    const list = 'daravel:queue:{default}:notify';
    redis.say(waiting[list]!, ['*2\r\n\$${list.length}\r\n$list\r\n\$1\r\n1']);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(back, [
      ['RPUSH', list, '1'],
    ]);
    const mails = 'daravel:queue:{mails}:notify';
    redis.say(waiting[mails]!, [
      '*2\r\n\$${mails.length}\r\n$mails\r\n\$1\r\n1',
    ]);
    await other.timeout(const Duration(seconds: 2));
    expect(back, hasLength(1));
  });
}
