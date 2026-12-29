import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `DB.rollbackAfter` (`refreshDatabase`) around a body that ends the
/// transaction with SQL: it cannot take that back, and must say so.
void main() => forEachDatabase(rollbackAfterEndedTests);

/// Also run on MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart.
void rollbackAfterEndedTests(DatabaseOpener open) {
  late DatabaseManager db;
  setUp(() async {
    db = open();
    final schema = await freshSchema(db, const ['ra_items']);
    await schema.create('ra_items', (table) => table.integer('n'));
  });
  tearDown(() async {
    await (await freshSchema(db, const ['ra_items'])).dropIfExists('ra_items');
    await db.closeAll();
  });

  Future<void> insert() => db.table('ra_items').insert({'n': 7});

  test('is an error that names the statement', () async {
    for (final sql in ['COMMIT', 'ROLLBACK; BEGIN; COMMIT']) {
      await expectLater(
        db.rollbackAfter(() async {
          await insert();
          await db.unprepared(sql);
        }),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('with COMMIT as SQL'),
          ),
        ),
        reason: sql,
      );
    }
    expect(await db.table('ra_items').count(), 1);
  });

  test('also when a ROLLBACK comes after what has saved', () async {
    for (final sqls in [
      ['COMMIT', 'BEGIN', 'ROLLBACK'],
      ['COMMIT; BEGIN; ROLLBACK'],
    ]) {
      await db.table('ra_items').delete();
      await expectLater(
        db.rollbackAfter(() async {
          await insert();
          for (final sql in sqls) {
            await db.unprepared(sql);
          }
        }),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('with a statement that saves, before its ROLLBACK'),
          ),
        ),
        reason: '$sqls',
      );
      expect(await db.table('ra_items').count(), 1);
    }
  });

  test('not after a ROLLBACK, which left nothing', () async {
    await db.rollbackAfter(() async {
      await insert();
      await db.unprepared('ROLLBACK');
    });
    expect(await db.table('ra_items').count(), 0);
  });

  test('but the error of the body is the one that is told', () async {
    await expectLater(
      db.rollbackAfter(() async {
        await db.unprepared('COMMIT');
        throw const FormatException('of the body');
      }),
      throwsFormatException,
    );
  });

  test('one that ends none is rolled back', () async {
    expect(
      await db.rollbackAfter(() async {
        await insert();
        await db.transaction(insert);
        return db.table('ra_items').count();
      }),
      2,
    );
    expect(await db.table('ra_items').count(), 0);
  });
}
