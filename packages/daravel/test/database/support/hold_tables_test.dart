// #808: test files run at once share one PostgreSQL database. Two that
// drop and create the same table at the same time failed in CI's
// integration run (`duplicate key value violates unique constraint
// "pg_type_typname_nsp_index"`). holdTables, which freshSchema takes, makes
// them wait for each other.
@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'test_databases.dart';

void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  final skip = (url ?? '').isEmpty ? 'DARAVEL_TEST_PG is not set' : null;

  test(
    'managers that recreate the same tables at once, each holding '
    'them, do not collide',
    () async {
      const tables = ['hold_tables_parent', 'hold_tables_child'];
      Future<void> recreate() async {
        final db = postgresFromUrl(url!);
        try {
          final release = await holdTables(db, tables);
          try {
            final schema = SchemaBuilder(await db.executor());
            for (final table in tables.reversed) {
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

      for (var round = 0; round < 5; round++) {
        await Future.wait([for (var i = 0; i < 6; i++) recreate()]);
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
