import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

import 'support/fake_redis.dart';

/// A Redis that is full deletes keys when its `maxmemory-policy` lets it, and
/// says nothing: a queued job, a session, a lock is gone. `dartisan doctor`
/// asks for the policy where one of them is kept.
void main() {
  late FakeRedis redis;
  var policy = 'allkeys-lru';
  var limit = 1 << 30;
  String? refusal;

  setUp(() async {
    policy = 'allkeys-lru';
    limit = 1 << 30;
    refusal = null;
    redis = await FakeRedis.listen();
    redis.answer = (args, _) {
      if (args.first.toUpperCase() != 'INFO') {
        return null;
      }
      final info =
          '# Memory\r\nused_memory:1024\r\nmaxmemory:$limit\r\n'
          'maxmemory_policy:$policy\r\n';
      return refusal ?? '\$${info.length}\r\n$info';
    };
  });
  tearDown(() => redis.stop());

  /// The findings about it, of an application with [env].
  Future<List<DoctorCheck>> found(
    Map<String, String> env, {
    bool production = false,
  }) async {
    final base = Directory.systemTemp.createTempSync('daravel_eviction');
    addTearDown(() => base.deleteSync(recursive: true));
    final checks = await DoctorCommand(
      () => Application.configure(basePath: base.path)
          .withRedis()
          .withSession()
          .withEnv({
            'APP_ENV': production ? 'production' : 'local',
            'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
            'DB_DATABASE': ':memory:',
            'REDIS_URL': redis.url,
            'REDIS_COMMAND_TIMEOUT': '300ms',
            'CACHE_STORE': 'memory',
            'SESSION_DRIVER': 'file',
            'QUEUE_CONNECTION': 'database',
            ...env,
          })
          .withLogLevel(LogLevel.emergency)
          .create(),
    ).diagnose(production: production);
    return [
      for (final check in checks)
        if (check.title.contains('maxmemory') ||
            check.title.startsWith('How ['))
          check,
    ];
  }

  for (final (env, holds) in [
    ({'QUEUE_CONNECTION': 'redis'}, 'queued jobs'),
    ({'SESSION_DRIVER': 'redis'}, 'sessions'),
    ({'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'redis'}, 'sessions'),
    ({'CACHE_STORE': 'redis'}, 'locks'),
    ({'CACHE_STORE': 'tiered'}, 'locks'),
    ({'QUEUE_UNIQUE_LOCK_STORE': 'redis'}, 'locks'),
    (
      {'QUEUE_CONNECTION': 'redis', 'CACHE_STORE': 'redis'},
      'queued jobs and locks',
    ),
  ]) {
    test('a Redis with $holds that may evict them is a warning '
        '($env)', () async {
      final check = (await found(env)).single;
      expect(check.status, CheckStatus.warning);
      expect(check.title, contains(holds));
      expect(check.title, contains('allkeys-lru'));
      expect(check.detail, contains('noeviction'));
    });
  }

  test('with --production it is a note: a deployment that worked must not '
      'stop at it', () async {
    final check = (await found({
      'QUEUE_CONNECTION': 'redis',
    }, production: true)).single;
    expect(check.status, CheckStatus.notice);
  });

  test('nothing to say: noeviction, no limit, or none of them in '
      'Redis', () async {
    policy = 'noeviction';
    expect(await found({'QUEUE_CONNECTION': 'redis'}), isEmpty);
    policy = 'allkeys-lru';
    limit = 0;
    expect(await found({'QUEUE_CONNECTION': 'redis'}), isEmpty);
    limit = 1 << 30;
    redis.commands.clear();
    expect(await found({}), isEmpty);
    expect(redis.commands, isEmpty, reason: 'it is not asked');
  });

  test('a policy for keys that expire takes sessions and locks, and no '
      'job', () async {
    policy = 'volatile-lru';
    // The locks of unique jobs are where the queue is, unless told.
    expect(
      await found({
        'QUEUE_CONNECTION': 'redis',
        'QUEUE_UNIQUE_LOCK_STORE': 'process',
      }),
      isEmpty,
    );
    final check = (await found({'QUEUE_CONNECTION': 'redis'})).single;
    expect(check.title, contains('holds locks and may'));
  });

  test('one that does not tell its policy is noted, not failed', () async {
    refusal = '-NOPERM this user has no permissions to run INFO';
    final check = (await found({'QUEUE_CONNECTION': 'redis'})).single;
    expect(check.status, CheckStatus.notice);
    expect(check.detail, contains('NOPERM'));
  });
}
