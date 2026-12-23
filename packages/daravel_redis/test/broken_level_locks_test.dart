@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/broken_level_locks.dart';

/// The Redis run of `daravel`'s `test/queue/broken_level_locks_test.dart`:
/// the locks on Redis, the jobs in the database. Runs only with
/// `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('broken_locks_'));
  tearDown(() => dir.deleteSync(recursive: true));

  group(
    'Redis:',
    () => brokenLevelLockTests(() async {
      final app = Application.configure(basePath: dir.path)
          .withRedis()
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'DB_CONNECTION': 'sqlite',
            'DB_DATABASE': '${dir.path}/main.sqlite',
            'QUEUE_CONNECTION': 'database',
            'QUEUE_UNIQUE_LOCK_STORE': 'redis',
            'REDIS_URL': url!,
            'REDIS_PREFIX': 'broken_locks_${pid}_${++_apps}:',
          })
          .withDatabaseConnection(
            'legacy',
            (_) => ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/legacy.sqlite',
            ),
          )
          .withMigrations(const [CreateJobsTable()])
          .withJobs(brokenLevelJobs)
          .create();
      await app.boot();
      await app.run(() => App.make<Migrator>().fresh());
      return app;
    }),
    skip: url == null ? 'Set DARAVEL_TEST_REDIS to run it.' : false,
  );
}

int _apps = 0;
