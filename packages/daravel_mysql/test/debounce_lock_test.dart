@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import '../../daravel/test/queue/debounce_lock_test.dart'
    show databaseEnvironment, debounceLockTests;

/// The MySQL and MariaDB run of `daravel`'s
/// `test/queue/debounce_lock_test.dart`. Not published (.pubignore): the
/// import reaches into the workspace. Runs only with `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  group(
    'MySQL',
    () => debounceLockTests(
      () => databaseEnvironment('mysql', url!),
      configure: (builder) =>
          builder.withDatabaseDriver('mysql', MySqlDriver.fromConfig),
    ),
    skip: url == null ? 'Set DARAVEL_TEST_MYSQL to run it.' : false,
  );
}
