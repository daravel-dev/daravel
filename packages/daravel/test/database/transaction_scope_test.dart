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

  group('a body that ends its transaction with SQL', () {
    Future<List<Object?>> names() async => [
      for (final row in await db.select('SELECT name FROM items')) row['name'],
    ];

    Matcher saying(String statement) => throwsA(
      isA<StateError>().having(
        (error) => error.message,
        'message',
        allOf(
          contains('with $statement as SQL'),
          contains(', so its work may be lost'),
          contains('throw in it to roll back'),
        ),
      ),
    );

    for (final (text, statement) in [
      ('ROLLBACK', 'ROLLBACK'),
      ('rollback transaction; BEGIN', 'ROLLBACK TRANSACTION'),
      ('SELECT 1; ROLLBACK', 'ROLLBACK'),
    ]) {
      test('is told no success after $text', () async {
        var runs = 0;
        final heard = <String>[];
        await expectLater(
          db.transaction(() async {
            runs++;
            await db.afterCommit(() => heard.add('commit'));
            db.afterRollback(() => heard.add('rollback'));
            await db.statement("INSERT INTO items VALUES ('a')");
            await db.unprepared(text);
          }, attempts: 3),
          saying(statement),
        );
        expect(runs, 1);
        expect(heard, ['rollback']);
        expect(await names(), isEmpty);
        await db.transaction(
          () => db.statement("INSERT INTO items VALUES ('b')"),
        );
        expect(await names(), ['b']);
      });
    }

    test('goes on after a ROLLBACK TO', () async {
      await db.transaction(() async {
        await db.statement("INSERT INTO items VALUES ('a')");
        await db.unprepared(
          "SAVEPOINT mine; INSERT INTO items VALUES ('b'); ROLLBACK TO mine",
        );
      });
      expect(await names(), ['a']);
    });

    for (final (name, script, fails, saved, rows) in [
      ('a COMMIT', 'COMMIT', false, true, ['a']),
      ('a COMMIT and another', 'COMMIT; BEGIN', false, true, ['a']),
      (
        'a COMMIT of what came after its ROLLBACK',
        "ROLLBACK; BEGIN; INSERT INTO items VALUES ('b'); COMMIT",
        false,
        true,
        ['b'],
      ),
      (
        'work that ran alone after its ROLLBACK',
        "ROLLBACK; INSERT INTO items VALUES ('b')",
        false,
        false,
        ['b'],
      ),
      (
        'a ROLLBACK after its COMMIT',
        "COMMIT; BEGIN; INSERT INTO items VALUES ('b'); ROLLBACK",
        false,
        false,
        ['a'],
      ),
      (
        'a script that failed in the transaction it had begun',
        'ROLLBACK; BEGIN; SELECT * FROM missing',
        true,
        false,
        <String>[],
      ),
      (
        'a script that failed after its ROLLBACK',
        'SELECT 1; ROLLBACK; SELECT * FROM missing',
        true,
        false,
        <String>[],
      ),
      (
        'a script that failed before its ROLLBACK',
        'SELECT * FROM missing; ROLLBACK',
        true,
        true,
        ['a'],
      ),
      (
        'a column named event before its ROLLBACK',
        'CREATE TABLE audit (event TEXT); ROLLBACK; BEGIN',
        false,
        false,
        <String>[],
      ),
      (
        'a trigger with an END before its ROLLBACK',
        'CREATE TRIGGER t AFTER INSERT ON items BEGIN SELECT 1; END; ROLLBACK',
        false,
        false,
        <String>[],
      ),
    ]) {
      test('is told ${saved ? 'success' : 'an error'} after $name', () async {
        final heard = <String>[];
        final done = db.transaction(() async {
          await db.afterCommit(() => heard.add('commit'));
          db.afterRollback(() => heard.add('rollback'));
          await db.statement("INSERT INTO items VALUES ('a')");
          final ran = db.unprepared(script);
          fails
              ? await expectLater(ran, throwsA(isA<QueryException>()))
              : await ran;
        });
        saved ? await done : await expectLater(done, saying('ROLLBACK'));
        // They are those of the first row.
        final isThere = saved && rows.contains('a');
        expect(heard, [isThere ? 'commit' : 'rollback']);
        expect(await names(), rows);
      });
    }

    test(
      'is not run again when the database is busy after its COMMIT',
      () async {
        final second = db.forConnection(
          'main',
          ConnectionConfig(
            driver: 'sqlite',
            database: db.config.connections['main']!.database,
            options: {'busy_timeout': 0},
          ),
        );
        addTearDown(second.closeAll);
        var runs = 0;
        await expectLater(
          second.transaction(() async {
            runs++;
            await second.statement("INSERT INTO items VALUES ('a')");
            await second.unprepared('COMMIT; BEGIN');
            final executor = await db.executor();
            await (executor as UnpreparedExecutor).unprepared(
              'BEGIN IMMEDIATE',
            );
            try {
              await second.statement("INSERT INTO items VALUES ('b')");
            } finally {
              await (executor as UnpreparedExecutor).unprepared('ROLLBACK');
            }
          }, attempts: 3),
          throwsA(
            isA<QueryException>().having(
              (error) => '$error',
              'message',
              contains('database is locked'),
            ),
          ),
        );
        expect(runs, 1);
        expect(await names(), ['a']);
      },
    );

    test('throws its own error, if it has one', () async {
      final mine = StateError('mine');
      await expectLater(
        db.transaction(() async {
          await db.statement('ROLLBACK');
          throw mine;
        }),
        throwsA(same(mine)),
      );
    });

    test('is a savepoint in the wrapper of a test', () async {
      await db.rollbackAfter(() async {
        await db.statement("INSERT INTO items VALUES ('a')");
        await db.transaction(
          () => db.statement("INSERT INTO items VALUES ('b')"),
        );
        // The end of the wrapper itself, which says nothing of it.
        await db.statement('ROLLBACK');
      });
      expect(await names(), isEmpty);
    });
  });

  test('whatever a body throws comes out as it is', () async {
    for (final thrown in <Object>[
      'sold out',
      7,
      true,
      (code: 1),
      StateError('broken'),
    ]) {
      await expectLater(
        db.transaction<void>(() async => throw thrown),
        throwsA(same(thrown)),
      );
      await expectLater(
        db.transaction<void>(() async {
          await db.table('items').insert({'name': 'kept'});
          await db.afterCommit(() => throw thrown);
        }),
        throwsA(same(thrown)),
      );
      await expectLater(
        db.transaction(() => db.transaction<void>(() async => throw thrown)),
        throwsA(same(thrown)),
      );
    }
    expect(await db.table('items').count(), 5);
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

  for (final nested in [false, true]) {
    test('a closed ${nested ? 'savepoint' : 'transaction'} rolls back even '
        'when its body catches the child error', () async {
      final callbacks = <String>[];
      var attempts = 0;
      final child = nested ? 'daravel_sp_3' : 'daravel_sp_2';
      final busy = SqliteException(extendedResultCode: 5, message: 'busy');

      Future<void> level() async {
        attempts++;
        await db.table('items').insert({'name': 'discard'});
        await db.afterCommit(() => callbacks.add('commit'));
        db.afterRollback(() => callbacks.add('rollback'));
        await expectLater(
          db.transaction(() async {
            // Lose only the child. SQLite would still accept a RELEASE
            // or COMMIT for the level that caught its error.
            await db.statement('RELEASE SAVEPOINT $child');
            throw busy;
          }),
          throwsA(same(busy)),
        );
        expect(db.transactionUsableOn(), isFalse);
      }

      Future<void> check() => expectLater(
        db.transaction(level, attempts: 2),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'failed rollback',
            contains(child),
          ),
        ),
      );

      if (nested) {
        await db.transaction(() async {
          await db.table('items').insert({'name': 'keep'});
          await check();
          expect(db.transactionUsableOn(), isTrue);
        });
      } else {
        await check();
      }
      expect(attempts, 1, reason: 'the retryable child error was caught');
      expect(callbacks, ['rollback']);
      expect((await db.table('items').get()).map((row) => row['name']), [
        if (nested) 'keep',
      ]);
    });
  }

  test('a refused PostgreSQL SAVEPOINT leaves no usable parent', () async {
    final driver = _AbortedTransaction();
    final pg = DatabaseManager(
      db.config,
      drivers: {'sqlite': (_, _) => driver},
    );
    addTearDown(pg.closeAll);
    final callbacks = <String>[];
    await expectLater(
      pg.transaction(() async {
        await pg.afterCommit(() => callbacks.add('commit'));
        pg.afterRollback(() => callbacks.add('rollback'));
        await expectLater(
          pg.transaction(() async => fail('savepoint was never established')),
          throwsA(same(driver.failure)),
        );
        expect(pg.transactionUsableOn(), isFalse);
      }),
      throwsStateError,
    );
    expect(callbacks, ['rollback']);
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
        throwsStateError,
      );
      expect(before, isTrue);
      expect(after, isFalse);
      expect(queried, isEmpty);
    });
  });

  group('holdsTransactionOn', () {
    test('sees a transaction on a connection around one on another, as '
        'inTransactionOn does', () async {
      expect(db.holdsTransactionOn('main'), isFalse);
      await db.transaction(() async {
        expect(db.holdsTransactionOn('main'), isTrue);
        expect(db.holdsTransactionOn('other'), isFalse);
        await db.transaction(() async {
          expect(db.inTransactionOn('main'), isTrue);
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

/// PostgreSQL refuses even SAVEPOINT after a statement failed.
final class _AbortedTransaction implements DatabaseDriver {
  final failure = StateError('transaction aborted');

  @override
  SqlDialect get dialect => SqlDialect.postgres;
  @override
  String get name => 'main';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(this);
  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    expect(sql, startsWith('SAVEPOINT '));
    throw failure;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
