@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// The suite of the framework, here for the MySQL driver. Not published
// (.pubignore): the import reaches into the workspace.
import '../../daravel/test/database/nested_connections_test.dart'
    show nestedConnectionTests, newSqliteFile, postgresAt, twoConnections;

/// Runs only when `DARAVEL_TEST_MYSQL` is set, and with PostgreSQL when
/// `DARAVEL_TEST_PG` is set too.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL not set', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  ConnectionConfig mysql({int pool = 1}) => ConnectionConfig(
    driver: 'mysql',
    database: uri.path.replaceFirst('/', ''),
    host: uri.host,
    port: uri.hasPort ? uri.port : 3306,
    username: user.first,
    password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
    options: {'pool': pool},
  );
  const drivers = {'mysql': MySqlDriver.fromConfig};

  for (final pool in [1, 3]) {
    group(
      'two MySQL connections, pools of $pool',
      () => nestedConnectionTests(
        () => twoConnections(
          mysql(pool: pool),
          mysql(pool: pool),
          drivers: drivers,
        ),
      ),
    );
  }
  group(
    'MySQL and SQLite',
    () => nestedConnectionTests(
      () => twoConnections(mysql(), newSqliteFile(), drivers: drivers),
    ),
  );
  final postgres = Platform.environment['DARAVEL_TEST_PG'];
  if (postgres != null && postgres.isNotEmpty) {
    group(
      'PostgreSQL and MySQL',
      () => nestedConnectionTests(
        () => twoConnections(
          postgresAt(postgres, pool: 1),
          mysql(),
          drivers: drivers,
        ),
      ),
    );
    group(
      'MySQL and PostgreSQL',
      () => nestedConnectionTests(
        () => twoConnections(
          mysql(),
          postgresAt(postgres, pool: 1),
          drivers: drivers,
        ),
      ),
    );
  }
}
