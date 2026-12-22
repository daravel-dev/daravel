import 'dart:async';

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

  test('late work sees only the levels still open', () async {
    final released = Completer<void>();
    final committed = Completer<void>();
    late Future<(int, int, bool)> afterRelease;
    late Future<(int, int, bool)> afterCommit;
    await db.transaction(() async {
      afterCommit = committed.future.then((_) => levels());
      await db.transaction(() async {
        afterRelease = released.future.then((_) => levels());
      });
      released.complete();
      expect(await afterRelease, (1, 1, true));
    });
    committed.complete();
    expect(await afterCommit, (0, 0, false));
  });

  test('a timed-out body no longer counts its own level', () async {
    Future<(int, int, bool)> afterTimeout() async {
      final resume = Completer<void>();
      final observed = Completer<(int, int, bool)>();
      await expectLater(
        db.transaction(() async {
          await resume.future;
          observed.complete(levels());
        }, timeout: const Duration(milliseconds: 20)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      resume.complete();
      return observed.future;
    }

    expect(await afterTimeout(), (0, 0, false));
    await db.transaction(() async {
      expect(await afterTimeout(), (1, 1, true));
    });
  });

  test('concurrent savepoints each see level two', () async {
    final container = Container()..instance<DatabaseManager>(db);
    await container.runScoped<void>('request', (_) async {
      await DB.transaction(() async {
        final depths = await Future.wait([
          DB.transaction(() async => DB.transactionLevel()),
          DB.transaction(() async => DB.transactionLevel()),
        ]);
        expect(depths, [2, 2]);
        expect(DB.transactionLevel(), 1);
      });
    });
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

  DatabaseManager twoConnections() {
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'a',
        connections: {
          'a': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          'b': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(db.closeAll);
    return db;
  }

  test('a transaction on b keeps the level on a visible', () async {
    final db = twoConnections();
    await db.transaction(connection: 'a', () async {
      expect(db.transactionLevel(connection: 'a'), 1);
      expect(db.transactionLevel(connection: 'b'), 0);
      await db.transaction(connection: 'b', () async {
        expect(db.transactionLevel(connection: 'a'), 1);
        expect(db.transactionLevel(connection: 'b'), 1);
        expect(db.applicationTransactionLevel(connection: 'a'), 1);
        expect(db.applicationTransactionLevel(connection: 'b'), 1);
        expect(db.inApplicationTransaction, isTrue);
        expect(db.inTransaction, isFalse);
      });
      expect(db.transactionLevel(connection: 'a'), 1);
      expect(db.transactionLevel(connection: 'b'), 0);
    });
  });

  test('the wrapper is excluded only on its own connection', () async {
    final db = twoConnections();
    await db.rollbackAfter(() async {
      expect(db.transactionLevel(connection: 'b'), 0);
      await db.transaction(connection: 'b', () async {
        expect(db.transactionLevel(connection: 'b'), 1);
        expect(db.applicationTransactionLevel(connection: 'b'), 1);
        expect(db.transactionLevel(), 1);
        expect(db.applicationTransactionLevel(), 0);
        expect(db.inApplicationTransaction, isFalse);
      });
    });
    await db.rollbackAfter(connection: 'b', () async {
      expect(db.transactionLevel(connection: 'b'), 1);
      expect(db.applicationTransactionLevel(connection: 'b'), 0);
      expect(db.applicationTransactionLevel(), 0);
    });
  });

  test('the wrapper is excluded only for its own manager', () async {
    final db = sqliteInMemory();
    final second = sqliteInMemory();
    addTearDown(db.closeAll);
    addTearDown(second.closeAll);
    await db.rollbackAfter(() async {
      expect(second.transactionLevel(), 0);
      await second.transaction(() async {
        expect(second.transactionLevel(), 1);
        expect(second.applicationTransactionLevel(), 1);
        expect(second.inApplicationTransaction, isTrue);
        expect(db.transactionLevel(), 1);
        expect(db.applicationTransactionLevel(), 0);
      });
    });
  });
}
