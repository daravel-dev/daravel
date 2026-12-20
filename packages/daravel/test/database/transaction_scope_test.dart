import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';

/// Transactions belong to one connection of one manager: queries on
/// another connection, or through another manager, never join them.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('tx_scope_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'main.sqlite'),
          ),
          'other': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'other.sqlite'),
          ),
        },
      ),
    );
    for (final name in ['main', 'other']) {
      final executor = await db.executor(name);
      await executor.execute('CREATE TABLE items (name TEXT)');
    }
  });

  tearDown(() async {
    await db.closeAll();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  test('another connection inside a transaction is not part of it', () async {
    await expectLater(
      db.transaction(() async {
        await db.table('items').insert({'name': 'main'});
        await db.table('items', connection: 'other').insert({'name': 'other'});
        expect(db.inTransaction, isTrue);
        throw StateError('roll back main');
      }),
      throwsStateError,
    );
    // The rollback of `main` does not undo the write on `other`, which went
    // to its own database instead of `main`'s transaction.
    expect(await db.table('items').count(), 0);
    expect(await db.table('items', connection: 'other').count(), 1);
  });

  test('a transaction on another connection is its own', () async {
    await db.transaction(() async {
      await db.table('items').insert({'name': 'outer'});
      await expectLater(
        db.transaction(() async {
          await db.table('items', connection: 'other').insert({'name': 'x'});
          throw StateError('roll back other');
        }, connection: 'other'),
        throwsStateError,
      );
    });
    expect(await db.table('items').count(), 1);
    expect(await db.table('items', connection: 'other').count(), 0);
  });

  test('a second manager inside a transaction uses its own database', () async {
    final copy = db.forConnection(
      'copy',
      ConnectionConfig(
        driver: 'sqlite',
        database: p.join(dir.path, 'other.sqlite'),
      ),
    );
    addTearDown(copy.closeAll);
    await db.transaction(() async {
      await db.table('items').insert({'name': 'main'});
      expect(copy.inTransaction, isFalse);
      expect(await copy.table('items').count(), 0);
      await copy.table('items').insert({'name': 'copy'});
    });
    expect(await db.table('items').count(), 1);
    expect(await copy.table('items').count(), 1);
  });

  test('nested calls on the same connection are still savepoints', () async {
    await db.transaction(() async {
      await db.table('items').insert({'name': 'kept'});
      await expectLater(
        db.transaction(() async {
          await db.table('items').insert({'name': 'undone'});
          expect(db.transactionDepth, 2);
          throw StateError('roll back the savepoint');
        }),
        throwsStateError,
      );
    });
    expect((await db.table('items').get()).map((r) => r['name']), ['kept']);
  });

  group('transactionUsableOn', () {
    test('is false outside a transaction and true inside one, on its own '
        'connection only', () async {
      expect(db.transactionUsableOn(), isFalse);
      await db.transaction(() async {
        expect(db.transactionUsableOn(), isTrue);
        expect(db.transactionUsableOn('main'), isTrue);
        expect(db.transactionUsableOn('other'), isFalse);
        await db.transaction(() async {
          expect(db.transactionUsableOn(), isTrue, reason: 'a savepoint');
        });
      });
    });

    test('is false once a savepoint that could not be rolled back ended the '
        'transaction, and runs no query: listeners see nothing', () async {
      final seen = <String>[];
      db.listen((query) => seen.add(query.sql));
      bool? before;
      bool? after;
      List<String>? queried;
      await expectLater(
        db.transaction(() async {
          before = db.transactionUsableOn();
          Object? failure;
          try {
            await db.transaction(() async {
              // The database ends the whole transaction: the savepoint goes
              // with it, so rolling back to it fails.
              await db.statement('ROLLBACK');
              throw StateError('the read failed');
            });
          } on Object catch (error) {
            failure = error;
          }
          expect(failure, isStateError);
          seen.clear();
          after = db.transactionUsableOn();
          queried = List.of(seen);
        }),
        // The commit finds no transaction: the database ended it.
        throwsA(isA<SqliteException>()),
      );
      expect(before, isTrue);
      expect(after, isFalse);
      expect(queried, isEmpty);
    });
  });

  group('holdsTransactionOn', () {
    test('sees a transaction on a connection around one on another, which '
        'inTransactionOn does not', () async {
      expect(db.holdsTransactionOn('main'), isFalse);
      await db.transaction(() async {
        expect(db.holdsTransactionOn('main'), isTrue);
        expect(db.holdsTransactionOn('other'), isFalse);
        await db.transaction(() async {
          expect(db.inTransactionOn('main'), isFalse);
          expect(db.holdsTransactionOn('main'), isTrue);
          expect(db.holdsTransactionOn('other'), isTrue);
          await db.transaction(() async {
            expect(db.holdsTransactionOn('main'), isTrue, reason: 'savepoint');
          }, connection: 'other');
        }, connection: 'other');
        expect(db.holdsTransactionOn('other'), isFalse);
      });
      expect(db.holdsTransactionOn(), isFalse);
    });

    test('is false once the transaction around timed out', () async {
      final after = Completer<bool>();
      await expectLater(
        db.transaction(() async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          after.complete(db.holdsTransactionOn('main'));
        }, timeout: const Duration(milliseconds: 50)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      expect(await after.future, isFalse);
    });

    test("is false for another manager's transaction", () async {
      final copy = db.forConnection(
        'main',
        ConnectionConfig(driver: 'sqlite', database: p.join(dir.path, 'x.db')),
      );
      addTearDown(copy.closeAll);
      await copy.transaction(() async {
        expect(db.holdsTransactionOn('main'), isFalse);
        expect(copy.holdsTransactionOn('main'), isTrue);
      });
    });
  });
}
