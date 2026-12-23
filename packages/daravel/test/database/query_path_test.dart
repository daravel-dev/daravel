import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The way of a query from `DB` to the driver: at once on an open connection.
void queryPathTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    await db.select('SELECT 1 AS x');
  });

  test('bindings that do not fit are the error of the future', () async {
    final wrong = db.select('SELECT ? AS x', const []);
    await expectLater(wrong, throwsA(anything));
    final many = db.select('SELECT 1 AS x', const [1]);
    await expectLater(many, throwsArgumentError);
    await expectLater(
      db.statement('SELECT 1', const [1]),
      throwsArgumentError,
    );
  });

  test('a query of an open connection is under way when the call returns, '
      'in order', () async {
    expect(db.readyExecutor(), isNotNull);
    final done = <int>[];
    await Future.wait([
      for (var i = 0; i < 20; i++)
        db.select('SELECT $i AS x').then((rows) {
          expect(rows.single['x'], i);
          done.add(i);
        }),
    ]);
    expect(done..sort(), [for (var i = 0; i < 20; i++) i]);
  });

  test('a closed connection is opened again', () async {
    await db.closeAll();
    expect(db.readyExecutor(), isNull);
    expect(await db.select('SELECT 2 AS x'), [
      {'x': 2},
    ]);
  });

  test('captures and waits are seen once a zone has them', () async {
    final (rows, queries) = await db.captureQueries(
      () => db.select('SELECT 3 AS x'),
    );
    expect(rows, [
      {'x': 3},
    ]);
    expect(queries.single.sql, 'SELECT 3 AS x');
    expect(
      (await db.captureQueries(() async {
        await db.transaction(() => db.select('SELECT 4 AS x'));
      })).$2.map((q) => q.sql),
      contains('SELECT 4 AS x'),
    );
  });

  test('work that was given up starts no query', () async {
    final token = CancellationToken()..cancel('enough');
    await expectLater(
      token.run(() => db.select('SELECT 1 AS x')),
      throwsA(isA<OperationCancelledException>()),
    );
  });
}

void main() => forEachDatabase(queryPathTests);
