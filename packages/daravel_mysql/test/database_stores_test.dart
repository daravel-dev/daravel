@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// The suites of the framework's `database` cache store, as orm_matrix_test.dart
// runs others. Not published (.pubignore): the imports reach into the
// workspace.
import '../../daravel/test/database/idempotent_database_test.dart'
    show idempotentDatabaseTests;
import '../../daravel/test/database/jwt_denylist_database_test.dart'
    show jwtDenylistDatabaseTests;
import '../../daravel/test/database/maintenance_database_test.dart'
    show maintenanceDatabaseTests;
import '../../daravel/test/database/support/store_server.dart';
import '../../daravel/test/queue/lost_release_database_test.dart'
    show lostReleaseDatabaseTests;

/// What keeps its state in the `cache` table: idempotent routes,
/// revoked JWTs and maintenance mode; and a queue whose database goes away
/// under a job. On MySQL or MariaDB with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('database stores (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  StoreServer server() => StoreServer(
    () async => url,
    connection: 'mysql',
    otherZone: const {'DB_TIMEZONE': '+07:00'},
    configure: (builder) =>
        builder.withDatabaseDriver('mysql', MySqlDriver.fromConfig),
  );

  group('idempotent routes', () => idempotentDatabaseTests(server()));
  group('JWT denylist', () => jwtDenylistDatabaseTests(server()));
  group('maintenance mode', () => maintenanceDatabaseTests(server()));
  group('a release that is lost', () => lostReleaseDatabaseTests(server()));
}
