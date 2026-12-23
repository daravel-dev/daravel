import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What [ask] gives in the body of a transaction on SQLite that is given up
/// while [ask] waits. Completes once that has happened.
Future<Future<T>> givenUp<T>(Future<T> Function() ask) async {
  final other = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'other',
      connections: {
        'other': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      },
    ),
  );
  addTearDown(other.closeAll);
  late Future<T> given;
  await expectLater(
    other.transaction(() async {
      given = ask()..ignore();
      await Completer<void>().future;
    }, timeout: const Duration(milliseconds: 100)),
    throwsA(isA<TransactionTimeoutException>()),
  );
  return given;
}
