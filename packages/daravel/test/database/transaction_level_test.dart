import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// #532: `transactionLevel` (Laravel's `DB::transactionLevel()`) counts
/// every open level, `rollbackAfter`'s (refreshDatabase's) included;
/// `applicationTransactionLevel` and `inApplicationTransaction` leave that
/// wrapper out, so a "must not run inside a transaction" guard can be
/// tested under refreshDatabase.
void transactionLevelTests(DatabaseOpener open) {
  late DatabaseManager db;
  setUp(() => db = open());
  tearDown(() => db.closeAll());

  (int, int, bool) levels() => (
    db.transactionLevel(),
    db.applicationTransactionLevel(),
    db.inApplicationTransaction,
  );

  test('without the wrapper both levels count every transaction', () async {
    expect(levels(), (0, 0, false));
    await db.transaction(() async {
      expect(levels(), (1, 1, true));
      await db.transaction(() async {
        expect(levels(), (2, 2, true));
      });
      expect(levels(), (1, 1, true));
    });
    expect(levels(), (0, 0, false));
  });

  test('inside rollbackAfter the application level leaves the wrapper '
      'out', () async {
    await db.rollbackAfter(() async {
      expect(db.inTransaction, isTrue);
      expect(levels(), (1, 0, false));
      await db.transaction(() async {
        expect(levels(), (2, 1, true));
        await db.transaction(() async {
          expect(levels(), (3, 2, true));
        });
      });
      expect(levels(), (1, 0, false));
    });
    expect(levels(), (0, 0, false));
  });
}

void main() {
  forEachDatabase(transactionLevelTests);

  test('the wrapper of one connection is not left out of another', () async {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          'other': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    await db.rollbackAfter(() async {
      expect(db.transactionLevel(connection: 'other'), 0);
      await db.transaction(connection: 'other', () async {
        expect(db.transactionLevel(connection: 'other'), 1);
        expect(db.applicationTransactionLevel(connection: 'other'), 1);
        // The default connection's level is hidden by the inner one, as
        // inTransaction is: never below 0.
        expect(db.applicationTransactionLevel(), 0);
      });
    });
    // Another manager's transaction is not the wrapper of this one.
    final second = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(second.closeAll);
    await db.rollbackAfter(() async {
      await second.transaction(() async {
        expect(second.applicationTransactionLevel(), 1);
        expect(second.inApplicationTransaction, isTrue);
      });
    });
    await db.rollbackAfter(connection: 'other', () async {
      expect(db.applicationTransactionLevel(connection: 'other'), 0);
      expect(db.applicationTransactionLevel(), 0);
    });
  });
}
