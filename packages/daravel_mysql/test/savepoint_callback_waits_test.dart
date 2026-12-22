@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/savepoint_callback_waits.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('callbacks on MySQL (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  savepointCallbackWaits(
    () => DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'mysql',
        connections: {
          'mysql': ConnectionConfig(
            driver: 'mysql',
            host: uri.host,
            port: uri.port,
            database: uri.pathSegments.first,
            username: Uri.decodeComponent(user.first),
            password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          ),
        },
      ),
      drivers: {'mysql': MySqlDriver.fromConfig},
    ),
  );
}
