import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:test/test.dart';

/// The cell path of the SQLite driver keeps the guards of `select`, and
/// only `paginateJson` reads cells: `paginate()` and `get()` hand out
/// ordinary maps.
void main() {
  late DatabaseManager db;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await db.statement(
      'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, seen TEXT)',
    );
    await db.statement(
      "INSERT INTO items VALUES (1, 'one', '2026-02-28 13:14:15'), "
      "(2, 'two', NULL)",
    );
  });
  tearDown(() => db.closeAll());

  /// What [run] ends with: its rows, or the type and text of its error.
  Future<Object?> outcome(
    Future<List<Map<String, Object?>>> Function() run,
  ) async {
    try {
      return [for (final row in await run()) Map<String, Object?>.of(row)];
    } on Object catch (error) {
      return '${error.runtimeType}: $error';
    }
  }

  test('the cells bind values as select binds them', () async {
    final executor = await db.executor();
    const byId = 'SELECT name FROM items WHERE id = ?';
    final cells = await ColumnSelect.run(executor, byId, [true]);
    expect(cells, isA<ColumnRows>());
    expect(cells, [
      {'name': 'one'},
    ]);
    const bySeen = 'SELECT name FROM items WHERE seen = ? OR id = ?';
    final bindings = [DateTime.utc(2026, 2, 28, 13, 14, 15), false];
    expect(
      await outcome(() => ColumnSelect.run(executor, bySeen, bindings)),
      await outcome(() => executor.select(bySeen, bindings)),
    );
  });

  test(
    'SQL that is not one statement is refused as select refuses it',
    () async {
      final executor = await db.executor();
      final nul = String.fromCharCode(0);
      for (final sql in ['SELECT 1; SELECT 2', '  ', 'SELECT 1 /* $nul */']) {
        final refused = await outcome(() => executor.select(sql));
        expect(refused, isA<String>(), reason: sql);
        expect(
          await outcome(() => ColumnSelect.run(executor, sql, const [])),
          refused,
          reason: sql,
        );
      }
    },
  );

  test('outside an open transaction the cells wait for its end', () async {
    final executor = await db.executor();
    final entered = Completer<void>();
    final release = Completer<void>();
    final transaction = db.transaction(() async {
      await db.table('items').insert({'id': 3, 'name': 'pending'});
      entered.complete();
      await release.future;
    });
    await entered.future;
    var answered = false;
    final outside = ColumnSelect.run(
      executor,
      'SELECT name FROM items ORDER BY id',
      const [],
    ).whenComplete(() => answered = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(answered, isFalse);
    release.complete();
    await transaction;
    final rows = await outside;
    expect(rows, isA<ColumnRows>());
    expect(rows, hasLength(3));
  });

  test('paginate() and get() hand out ordinary maps', () async {
    final builder = db.table('items').orderBy('id');
    await builder.paginateJson(columns: ['id', 'name']);
    final page = await builder.clone().select(['id', 'name']).paginate();
    expect(page.items, isNot(isA<ColumnRows>()));
    page.items.first['extra'] = 1;
    expect(page.items.first, {'id': 1, 'name': 'one', 'extra': 1});
    final rows = await builder.clone().select(['id', 'name']).get();
    expect(rows, isNot(isA<ColumnRows>()));
    rows.add({'id': 9});
    expect(rows, hasLength(3));
  });
}
