@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/database/support/driver_values.dart';

/// The values of [MySqlDriver] against a real server. Runs when
/// `DARAVEL_TEST_MYSQL` is set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'mysql values (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }
  final uri = Uri.parse(url);
  mysqlValues(
    'MySqlDriver',
    () => MySqlDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: uri.userInfo.split(':').first,
      password: Uri.decodeComponent(uri.userInfo.split(':').last),
      maxConnections: 2,
      allowPublicKeyRetrieval: true,
      initCommands: const ["SET SESSION sql_mode = ''"],
    ),
  );
}
