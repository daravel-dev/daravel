// #808: test files run at once share one PostgreSQL database. Two that
// drop and create the same table at the same time failed in CI's
// integration run (`duplicate key value violates unique constraint
// "pg_type_typname_nsp_index"`). holdTables, which freshSchema takes, makes
// them wait for each other.
@Tags(['integration'])
library;

import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'test_databases.dart';

void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  final skip = (url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;

  test(
    'test files (isolates) that recreate the same tables at once, each '
    'holding them, do not collide',
    () async {
      final other = url!;
      for (var round = 0; round < 5; round++) {
        await Future.wait([
          for (var i = 0; i < 6; i++) Isolate.run(() => _recreate(other)),
        ]);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  group('within one test file (one isolate)', () {
    const table = 'hold_tables_twice';

    test(
      'freshSchema twice on one table (setUp, then the test or a '
      'teardown) does not wait on itself',
      () async {
        final db = postgresFromUrl(url!);
        addTearDown(db.closeAll);
        await freshSchema(db, [table]);
        await freshSchema(db, [table]);
      },
      skip: skip,
      timeout: const Timeout(Duration(seconds: 20)),
    );

    for (final (name, firstOut) in [
      ('the first released first', true),
      ('the last released first', false),
    ]) {
      test(
        'two holds of one table, $name, both end, and another isolate '
        'takes it then',
        () async {
          final db = postgresFromUrl(url!);
          addTearDown(db.closeAll);
          final first = await holdTables(db, [table]);
          final second = await holdTables(db, [table]);
          await (firstOut ? first : second)();
          await (firstOut ? second : first)();
          final other = url;
          await Isolate.run(() async {
            final db = postgresFromUrl(other);
            try {
              await (await holdTables(db, [table]))();
            } finally {
              await db.closeAll();
            }
          }).timeout(const Duration(seconds: 10));
        },
        skip: skip,
        timeout: const Timeout(Duration(seconds: 20)),
      );
    }
  });
}

/// What a test file does with the tables of [_tables]: holds them, drops
/// and creates them.
Future<void> _recreate(String url) async {
  final db = postgresFromUrl(url);
  try {
    final release = await holdTables(db, _tables);
    try {
      final schema = SchemaBuilder(await db.executor());
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
      await schema.create('hold_tables_parent', (t) {
        t.id();
        t.string('name');
      });
      await schema.create('hold_tables_child', (t) {
        t.id();
        t.foreignId('parent_id').constrained('hold_tables_parent');
      });
    } finally {
      await release();
    }
  } finally {
    await db.closeAll();
  }
}

const List<String> _tables = ['hold_tables_parent', 'hold_tables_child'];
