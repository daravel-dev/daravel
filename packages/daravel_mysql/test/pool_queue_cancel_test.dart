@Tags(['integration', 'resilience'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// The framework's suite, run here because only this package has the MySQL
// driver. Not published (.pubignore): the imports reach into the workspace.
import '../../daravel/test/database/pool_queue_cancel_test.dart'
    show poolQueueTests;
import '../../daravel/test/database/support/pool_loans.dart' show ledgerOpener;

/// #993: requests that queue for the only connection of a pool. Runs only
/// when `DARAVEL_TEST_MYSQL` is set (CI: MySQL 8.4, MariaDB 11).
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('pool queue (skipped: DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  final uri = Uri.parse(url);
  final user = uri.userInfo.split(':');
  poolQueueTests(
    ledgerOpener(
      'mysql',
      (pool) => ConnectionConfig(
        driver: 'mysql',
        database: uri.path.replaceFirst('/', ''),
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        options: {'pool': pool},
      ),
      MySqlDriver.fromConfig,
    ),
  );
}
