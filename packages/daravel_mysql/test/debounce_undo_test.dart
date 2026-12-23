@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/queue/debounce_lock_test.dart'
    show databaseEnvironment;
import '../../daravel/test/support/debounce_undo.dart';

/// The MySQL and MariaDB run of `daravel`'s
/// `test/queue/debounce_undo_test.dart`. Runs only with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  group(
    'MySQL',
    () => debounceUndoTests(() async {
      final app = Application.configure(basePath: '.')
          .withEnv({
            'APP_ENV': 'testing',
            'LOG_CHANNEL': 'null',
            'QUEUE_CONNECTION': 'database',
            ...databaseEnvironment('mysql', url!),
          })
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
          .withJobs([JobDefinition('settle', (_) => const Settle())])
          .create();
      await app.boot();
      await app.run(() => App.make<Migrator>().fresh());
      return app;
    }),
    skip: url == null ? 'Set DARAVEL_TEST_MYSQL to run it.' : false,
  );
}
