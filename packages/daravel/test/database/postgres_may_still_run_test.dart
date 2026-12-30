import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:test/test.dart';

void main() {
  test('a read whose caller was told before the server was asked to stop it '
      'may still run', () {
    final driver = PostgresDriver(host: 'db', database: 'd');
    expect(
      driver.mayStillRun(
        TimeoutException(
          'Query timed out. It shared its connection, so the server was not '
          'asked to cancel it.',
        ),
      ),
      isTrue,
    );
    expect(driver.mayStillRun(TimeoutException(pgNotCancelled)), isTrue);
    expect(driver.mayStillRun(TimeoutException('Query timed out.')), isFalse);
  });
}
