@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/database/support/odd_ends.dart';
import 'support/trusted_makers.dart';

/// The bodies of `support/odd_ends.dart`, as PostgreSQL and SQLite have them, on
/// MySQL or MariaDB: `DARAVEL_TEST_MYSQL=mysql://user:password@host/db`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'odd ends of a transaction (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  // Some bodies make a trigger or a function.
  setUpAll(trustMakersOfFunctions);
  oddEnds({
    'MySQL': () => DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            database: uri.path.substring(1),
            host: uri.host,
            port: uri.hasPort ? uri.port : 3306,
            username: user.first,
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
            options: const {'pool': 2},
          ),
        },
      ),
      drivers: const {'mysql': MySqlDriver.fromConfig},
    ),
  });
}
