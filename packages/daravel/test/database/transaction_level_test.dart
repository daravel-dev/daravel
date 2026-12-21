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

  const config = DatabaseConfig(
    defaultConnection: 'sqlite',
    connections: {
      'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      'other': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
    },
  );
  DatabaseManager open() {
    final db = DatabaseManager(config);
    addTearDown(db.closeAll);
    return db;
  }

  test(
    'nested connections retain the outer transaction and its callbacks',
    () async {
      final db = open();
      final calls = <String>[];
      await db.transaction(() async {
        await db.transaction(connection: 'other', () async {
          expect(db.transactionLevel(), 1);
          expect(db.applicationTransactionLevel(), 1);
          expect(db.inApplicationTransaction, isTrue);
          expect(db.transactionLevel(connection: 'other'), 1);
          await db.afterCommit(() => calls.add('outer'));
          await db.transaction(() async {
            expect(db.transactionLevel(), 2);
            expect(db.applicationTransactionLevel(), 2);
            expect(db.transactionLevel(connection: 'other'), 1);
            await db.afterCommit(() => calls.add('inner'));
          });
        });
        expect(calls, isEmpty);
      });
      expect(calls, ['outer', 'inner']);
    },
  );

  test(
    'named savepoints use their own depth across the default connection',
    () async {
      final db = open();
      await db.transaction(connection: 'other', () async {
        expect(db.inTransaction, isFalse);
        await db.transaction(() async {
          await db.transaction(connection: 'other', () async {
            expect(db.transactionLevel(), 1);
            expect(db.transactionLevel(connection: 'other'), 2);
            expect(db.applicationTransactionLevel(connection: 'other'), 2);
            await db.transaction(() async {
              expect(db.transactionLevel(), 2);
              expect(db.applicationTransactionLevel(), 2);
              expect(db.transactionLevel(connection: 'other'), 2);
            });
            expect(db.transactionLevel(), 1);
          });
          expect(db.transactionLevel(connection: 'other'), 1);
        });
        expect(db.transactionLevel(), 0);
        expect(db.transactionLevel(connection: 'other'), 1);
      });
    },
  );

  test('the outer connection owns its writes and rollback callbacks', () async {
    final db = open();
    await db.statement('CREATE TABLE items (id INTEGER)');
    final calls = <String>[];
    await expectLater(
      db.transaction(() async {
        await db.transaction(connection: 'other', () async {
          await db.statement('INSERT INTO items VALUES (1)');
          db.afterRollback(() => calls.add('outer'));
          await db.transaction(() async {
            db.afterRollback(() => calls.add('inner'));
          });
        });
        throw StateError('roll back A');
      }),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'roll back A'),
      ),
    );
    expect(await db.table('items').count(), 0);
    expect(calls, ['outer', 'inner']);
  });

  test(
    'returning to a wrapped connection uses its savepoint even with a pool',
    () async {
      final pool = _Pool();
      final manager = DatabaseManager(
        config,
        drivers: {
          'sqlite': (name, connection) => name == 'sqlite'
              ? pool
              : SqliteDriver.fromConfig(name, connection),
        },
      );
      addTearDown(manager.closeAll);
      var committed = false;
      await manager.rollbackAfter(() async {
        await manager.transaction(connection: 'other', () async {
          await manager.transaction(() async {
            expect(manager.inApplicationTransaction, isTrue);
            expect(manager.applicationTransactionLevel(), 1);
            expect(manager.transactionLevel(), 2);
            await manager.afterCommit(() => committed = true);
            expect(committed, isFalse);
          });
          expect(committed, isTrue);
          expect(manager.applicationTransactionLevel(), 0);
          expect(manager.transactionLevel(), 1);
        });
      });
      expect(pool.begins, 1);
    },
  );

  test('the named guard checks the connection that will be used', () async {
    final db = open();
    final container = Container()..instance<DatabaseManager>(db);
    await container.runScoped<void>('request', (_) async {
      const name = 'other';
      await DB.transaction(connection: name, () async {
        expect(DB.inApplicationTransaction, isFalse);
        expect(DB.transactionLevel(connection: name), 1);
        expect(DB.applicationTransactionLevel(connection: name) > 0, isTrue);
      });
    });
  });

  test('the wrapper of one connection is not left out of another', () async {
    final db = open();
    await db.rollbackAfter(() async {
      expect(db.transactionLevel(connection: 'other'), 0);
      await db.transaction(connection: 'other', () async {
        expect(db.transactionLevel(connection: 'other'), 1);
        expect(db.applicationTransactionLevel(connection: 'other'), 1);
        expect(db.transactionLevel(), 1);
        expect(db.applicationTransactionLevel(), 0);
      });
    });
    // Another manager's transaction is not the wrapper of this one.
    final second = open();
    await db.rollbackAfter(() async {
      await second.transaction(() async {
        expect(db.transactionLevel(), 1);
        expect(db.applicationTransactionLevel(), 0);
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

/// Each BEGIN gets its own connection, so a second BEGIN on the same
/// driver can proceed instead of waiting for the first one to finish.
final class _Pool implements DatabaseDriver {
  int begins = 0;

  @override
  Future<void> connect() async {}

  @override
  Future<void> close() async {}

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    begins++;
    final session = SqliteDriver(path: ':memory:');
    await session.connect();
    try {
      return await session.transaction(body);
    } finally {
      await session.close();
    }
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
