@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/savepoint_callback_waits.dart';
import 'support/test_databases.dart';

/// `DARAVEL_TEST_PG=postgres://user:password@127.0.0.1:5432/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'callbacks on PostgreSQL (DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final given = postgresFromUrl(url).config.connections['pgsql']!;
  savepointCallbackWaits(
    () => DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            host: given.host,
            port: given.port,
            database: given.database,
            username: given.username,
            password: given.password,
            // Transactions here are idle on purpose. The role's default is
            // changed by postgres_migration_lock_test.dart, at the same time.
            options: {...given.options, 'idle_transaction_timeout': 60},
          ),
        },
      ),
    ),
  );
}
