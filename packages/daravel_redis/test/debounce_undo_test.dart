@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/debounce_undo.dart';

/// The Redis run of `daravel`'s `test/queue/debounce_undo_test.dart`: the
/// locks on Redis, the jobs in the database. Runs only with
/// `DARAVEL_TEST_REDIS`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('debounce_undo_'));
  tearDown(() => dir.deleteSync(recursive: true));

  group(
    'Redis',
    () => debounceUndoTests(() async {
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
            'REDIS_PREFIX': 'debounce_undo_${pid}_${++_apps}:',
          })
          .withMigrations(const [CreateJobsTable()])
          .withJobs([JobDefinition('settle', (_) => const Settle())])
          .create();
      await app.boot();
      await app.run(() => App.make<Migrator>().fresh());
      return app;
    }),
    skip: url == null ? 'Set DARAVEL_TEST_REDIS to run it.' : false,
  );
}

int _apps = 0;
