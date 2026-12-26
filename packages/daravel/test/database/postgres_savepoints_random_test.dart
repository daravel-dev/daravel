@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/savepoint_walks.dart';

/// The random bodies of `support/savepoint_walks.dart` on both PostgreSQL
/// clients. `daravel_mysql/test/savepoints_random_test.dart` has them on MySQL
/// and MariaDB.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test(
      'random savepoints (skipped: DARAVEL_TEST_PG not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  savepointWalks({
    for (final client in ['daravel', 'package'])
      client: () => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'pgsql',
          connections: {
            'pgsql': ConnectionConfig(
              driver: 'pgsql',
              database: uri.path.replaceFirst('/', ''),
              host: uri.host,
              port: uri.hasPort ? uri.port : 5432,
              username: user.first,
              password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
              options: {'pool': 2, 'sslmode': 'disable', 'client': client},
            ),
          },
        ),
      ),
  }, dialect: SqlDialect.postgres);
}
