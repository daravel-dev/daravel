@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/queue/debounce_lock_test.dart'
    show databaseEnvironment;
import '../../daravel/test/support/broken_level_locks.dart';

/// The MySQL and MariaDB run of `daravel`'s
/// `test/queue/broken_level_locks_test.dart`. Runs only with
/// `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  Future<Application> boot(String store) async {
    ConnectionConfig memory(_) =>
        const ConnectionConfig(driver: 'sqlite', database: ':memory:');
    final app = Application.configure(basePath: '.')
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'QUEUE_CONNECTION': 'database',
          'QUEUE_UNIQUE_LOCK_STORE': store,
          ...databaseEnvironment('mysql', url!),
        })
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withDatabaseConnection('legacy', memory)
        .withDatabaseConnection('locks', memory)
        .withCacheStore(
          'locks',
          (c) => DatabaseStore(c.make<DatabaseManager>(), connection: 'locks'),
        )
        .withMigrations(const [CreateJobsTable(), CreateCacheTable()])
        .withJobs(brokenLevelJobs)
        .create();
    await app.boot();
    await app.run(() async {
      await App.make<Migrator>().fresh();
      await const CreateCacheTable().up(await Schema.builder('locks'));
    });
    return app;
  }

  final skip = url == null ? 'Set DARAVEL_TEST_MYSQL to run it.' : false;
  group('MySQL,', () {
    brokenLevelStoreTest('the database store', () => boot('database'));
    for (final store in ['process', 'locks']) {
      group('the $store store:', () => brokenLevelLockTests(() => boot(store)));
    }
  }, skip: skip);
}
