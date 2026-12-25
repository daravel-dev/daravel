@Tags(['integration', 'resilience'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

// Not published (.pubignore): the import reaches into the core's tests.
import '../../daravel/test/database/byte_cuts_test.dart'
    show Ending, byteCutTests;

void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';
  if (url.isEmpty) {
    test('cut at every byte (DARAVEL_TEST_MYSQL not set)', () {}, skip: true);
    return;
  }
  byteCutTests(
    url,
    table: 'byte_cuts',
    drivers: {'mysql': MySqlDriver.fromConfig},
    // Silent only when asked for: START TRANSACTION and COMMIT are waited for
    // without end.
    endings: [
      Ending.closed,
      Ending.reset,
      if (Platform.environment['DARAVEL_TEST_BYTES_SILENT'] == '1')
        Ending.silent,
    ],
  );
}
