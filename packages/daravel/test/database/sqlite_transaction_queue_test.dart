import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// SQLite runs one transaction at a time on its connection. One that waits for
/// its turn behind another heard neither its `timeout:` nor a cancel.
void main() {
  late DatabaseManager db;
  late Completer<void> release;
  late Future<void> first;
  const soon = Duration(seconds: 3);

  setUp(() async {
    db = sqliteInMemory();
    await db.statement('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    final entered = Completer<void>();
    release = Completer<void>();
    first = db.transaction(() async {
      entered.complete();
      await release.future;
      await db.statement('INSERT INTO t VALUES (1)');
    });
    await entered.future;
  });
  tearDown(() async {
    if (!release.isCompleted) {
      release.complete();
    }
    await first;
    await db.closeAll();
  });

  Future<int> count() async =>
      (await db.select('SELECT count(*) AS n FROM t')).single['n']! as int;

  test('its timeout ends the wait', () async {
    var began = false;
    await expectLater(
      db
          .transaction(() async {
            began = true;
          }, timeout: const Duration(milliseconds: 50))
          .timeout(soon),
      throwsA(isA<TransactionTimeoutException>()),
    );
    release.complete();
    await first;
    // Behind it, in the turn it would have had.
    await db.transaction(() => db.statement('INSERT INTO t VALUES (2)'));
    expect(began, isFalse);
    expect(await count(), 2);
  });

  test('a cancel ends the wait', () async {
    final token = CancellationToken();
    var began = false;
    final waiting = token.run(
      () => db.transaction(() async {
        began = true;
      }),
    );
    final ended = expectLater(
      waiting.timeout(soon),
      throwsA(isA<OperationCancelledException>()),
    );
    await Future<void>.delayed(Duration.zero);
    token.cancel('gone');
    await ended;
    expect(release.isCompleted, isFalse);
    release.complete();
    await first;
    await db.transaction(() async {});
    expect(began, isFalse);
  });

  test('one that gave up does not let the next in before its turn', () async {
    final order = <String>[];
    final second = expectLater(
      db.transaction(
        () async => order.add('second'),
        timeout: const Duration(milliseconds: 20),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    final third = db.transaction(() async => order.add('third'));
    await second;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(order, isEmpty);
    release.complete();
    await third;
    expect(order, ['third']);
    expect(await count(), 1);
  });
}
