import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:sqlite3/sqlite3.dart' show SqliteException, sqlite3;
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// Opens a manager with the connections `a`, the default one, and `b`.
typedef TwoConnections = DatabaseManager Function();

/// Transactions on two connections, one inside the other: each connection
/// knows its own, so what names `a` inside one on `b` that is itself inside
/// one on `a` is part of that one, as in Laravel.
void nestedConnectionTests(TwoConnections open) {
  late DatabaseManager db;
  // Two names may be one database: a table for each.
  const tables = {'a': 'nested_rows_a', 'b': 'nested_rows_b'};

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    for (final MapEntry(key: name, value: table) in tables.entries) {
      final release = await holdTables(
        db.forConnection(name, db.config.connections[name]!),
        db.dialectOf(name) == SqlDialect.postgres ? [table] : const [],
      );
      addTearDown(release);
      Future<void> drop() =>
          db.statement('DROP TABLE IF EXISTS $table', null, name);
      await drop();
      addTearDown(drop);
      await db.statement(
        'CREATE TABLE $table (id INTEGER PRIMARY KEY)',
        null,
        name,
      );
    }
  });

  Future<int> insert(String on, int id) =>
      db.table(tables[on]!, connection: on).insert({'id': id});
  Future<List<Object?>> ids(String on) async =>
      await db.table(tables[on]!, connection: on).orderBy('id').pluck('id')
          as List<Object?>;
  Future<List<Object?>> rows() async => [await ids('a'), await ids('b')];
  Future<T> on<T>(
    String name,
    Future<T> Function() body, {
    Duration? timeout,
  }) => db.transaction(body, connection: name, timeout: timeout);

  /// What the readers say of `a` and of `b`, which have to agree.
  (int, int) levels() {
    for (final name in ['a', 'b']) {
      final level = db.transactionLevel(connection: name);
      expect(db.applicationTransactionLevel(connection: name), level);
      expect(db.inTransactionOn(name), level > 0, reason: name);
      expect(db.transactionUsableOn(name), level > 0, reason: name);
      expect(db.holdsTransactionOn(name), level > 0, reason: name);
    }
    expect(db.inTransaction, db.transactionLevel() > 0);
    return (
      db.transactionLevel(connection: 'a'),
      db.transactionLevel(connection: 'b'),
    );
  }

  test('a query on a inside b is part of a', () async {
    await expectLater(
      on('a', () async {
        await insert('a', 1);
        await on('b', () async {
          expect(await ids('a'), [1]);
          await insert('a', 2);
          await insert('b', 1);
        });
        expect(await ids('a'), [1, 2]);
        throw const FormatException('a rolls back');
      }),
      throwsFormatException,
    );
    expect(await ids('a'), isEmpty);
    // b has committed by itself, as ever.
    expect(await ids('b'), [1]);
  });

  test('a transaction on a inside b is a savepoint of a', () async {
    final events = <String>[];
    db.listenTransactions((event) {
      if (event is DbTransactionBeginning) {
        events.add('${event.connectionName}${event.depth}');
      }
    });
    await on('a', () async {
      await insert('a', 1);
      await on('b', () async {
        await on('a', () => insert('a', 2));
        await expectLater(
          on('a', () async {
            await insert('a', 3);
            throw const FormatException('only this one');
          }),
          throwsFormatException,
        );
        await insert('b', 1);
      });
      await insert('a', 4);
    });
    expect(await ids('a'), [1, 2, 4]);
    expect(await ids('b'), [1]);
    expect(events, ['a1', 'b1', 'a2', 'a2']);
  });

  test('a listener of a query on a inside b is inside both', () async {
    final seen = <(int, int)>{};
    db.listen((_) => seen.add(levels()));
    await on('a', () => on('b', () => insert('a', 1)));
    expect(seen, {(1, 1)});
  });

  test('the levels of a > b > a > b, and what each rolls back', () async {
    Future<void> run(String? failing) => on('a', () async {
      Future<void> step(String name, String on, int id) async {
        await insert(on, id);
        if (name == failing) {
          throw FormatException(name);
        }
      }

      expect(levels(), (1, 0));
      await on('b', () async {
        expect(levels(), (1, 1));
        await on('a', () async {
          expect(levels(), (2, 1));
          await on('b', () async {
            expect(levels(), (2, 2));
            await insert('a', 40);
            await step('b2', 'b', 41);
          });
          expect(levels(), (2, 1));
          await step('a2', 'a', 30);
        });
        expect(levels(), (1, 1));
        await step('b1', 'b', 20);
      });
      expect(levels(), (1, 0));
      await step('a1', 'a', 10);
    });

    final kept = <String?, (List<int>, List<int>)>{
      null: ([10, 30, 40], [20, 41]),
      'b2': (<int>[], <int>[]),
      'a2': (<int>[], <int>[]),
      'b1': (<int>[], <int>[]),
      'a1': (<int>[], [20, 41]),
    };
    for (final MapEntry(key: failing, value: (a, b)) in kept.entries) {
      failing == null
          ? await run(null)
          : await expectLater(run(failing), throwsFormatException);
      expect(await rows(), [a, b], reason: '$failing');
      for (final name in ['a', 'b']) {
        await db.table(tables[name]!, connection: name).delete();
      }
    }
    expect(levels(), (0, 0));
  });

  test('savepoints on a at every depth have names of their own', () async {
    await on('a', () async {
      await on('a', () async {
        await insert('a', 1);
        await on('b', () async {
          await expectLater(
            on('a', () async {
              await insert('a', 2);
              throw const FormatException('inner');
            }),
            throwsFormatException,
          );
          await on('a', () => insert('a', 3));
        });
        await insert('a', 4);
      });
    });
    expect(await ids('a'), [1, 3, 4]);
  });

  group('callbacks', () {
    test(
      'belong to the innermost transaction, whatever its connection',
      () async {
        final ran = <String>[];
        Future<void> run({String? failing}) => on('a', () async {
          await on('b', () async {
            await db.afterCommit(() => ran.add('b committed'));
            db.afterRollback(() => ran.add('b rolled back'));
            await on('a', () async {
              await db.afterCommit(() => ran.add('a committed'));
              db.afterRollback(() => ran.add('a rolled back'));
            });
            ran.add('b ends');
            if (failing == 'b') {
              throw const FormatException('b');
            }
          }).catchError((Object _) {}, test: (_) => failing == 'b');
          ran.add('a ends');
          if (failing == 'a') {
            throw const FormatException('a');
          }
        });

        await run();
        expect(ran, ['b ends', 'b committed', 'a ends', 'a committed']);
        ran.clear();
        await run(failing: 'b');
        expect(ran, ['b ends', 'b rolled back', 'a ends', 'a committed']);
        ran.clear();
        await expectLater(run(failing: 'a'), throwsFormatException);
        expect(ran, ['b ends', 'b committed', 'a ends', 'a rolled back']);
      },
    );

    test('what a callback of b does on a is part of a', () async {
      await expectLater(
        on('a', () async {
          await on('b', () async {
            await insert('b', 1);
            await db.afterCommit(() => insert('a', 1));
          });
          expect(await ids('a'), [1]);
          throw const FormatException('a');
        }),
        throwsFormatException,
      );
      expect(await ids('a'), isEmpty);
    });

    test('afterOutcome waits for every transaction around, once', () async {
      for (final failing in [null, 'a2', 'b', 'a']) {
        final told = <String>[];
        void fail(String name) =>
            name == failing ? throw FormatException(name) : null;
        await on('a', () async {
          await on('b', () async {
            await on('a', () async {
              await DatabaseManager.afterOutcome(
                committed: () async => told.add('committed'),
                rolledBack: () async => told.add('rolled back'),
              );
              fail('a2');
            }).catchError((Object _) {}, test: (_) => failing == 'a2');
            fail('b');
          }).catchError((Object _) {}, test: (_) => failing == 'b');
          expect(told, isNot(contains('committed')), reason: '$failing');
          fail('a');
        }).catchError((Object _) {}, test: (_) => failing == 'a');
        expect(told, [failing == null ? 'committed' : 'rolled back']);
      }
    });
  });

  group('when a has ended and b goes on', () {
    test('by its timeout: b stays its own, and a takes nothing more', () async {
      final wait = Completer<void>();
      final refused = <Object>[];
      late Future<void> inner;
      await expectLater(
        on('a', () async {
          await insert('a', 1);
          inner = on('b', () async {
            await insert('b', 1);
            await wait.future;
            for (final work in <Future<Object?> Function()>[
              () => insert('a', 2),
              () => on('a', () => insert('a', 3)),
            ]) {
              try {
                await work();
              } on Object catch (error) {
                refused.add(error);
              }
            }
            expect(levels(), (0, 1));
            await insert('b', 2);
          });
          await inner;
        }, timeout: const Duration(milliseconds: 150)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      wait.complete();
      await inner;
      expect(refused, everyElement(isA<TransactionTimeoutException>()));
      expect(refused, hasLength(2));
      expect(await ids('a'), isEmpty);
      expect(await ids('b'), [1, 2]);
    });

    test('by its timeout: b does not wait for its savepoint on a', () async {
      late Future<void> inner;
      Object? told;
      await expectLater(
        db.transaction(
          () => inner = on('b', () async {
            await insert('b', 1);
            try {
              await on('a', () => Completer<void>().future);
            } on TransactionTimeoutException catch (error) {
              told = error;
            }
            await insert('b', 2);
          }),
          connection: 'a',
          timeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TransactionTimeoutException>()),
      );
      await inner;
      expect(told, isA<TransactionTimeoutException>());
      expect(await rows(), [
        isEmpty,
        [1, 2],
      ]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('by returning without it: a commits, and is over for b', () async {
      final wait = Completer<void>();
      late Future<void> inner;
      await on('a', () async {
        await insert('a', 1);
        final begun = Completer<void>();
        inner = on('b', () async {
          begun.complete();
          await wait.future;
          await expectLater(insert('a', 2), throwsStateError);
          await expectLater(on('a', () => insert('a', 3)), throwsStateError);
          await insert('b', 1);
        });
        await begun.future;
      });
      wait.complete();
      await inner;
      expect(await ids('a'), [1]);
      expect(await ids('b'), [1]);
    });

    test('with its savepoint inside b still open: a rolls back', () async {
      final wait = Completer<void>();
      late Future<void> inner;
      await expectLater(
        on('a', () async {
          final begun = Completer<void>();
          inner = expectLater(
            on(
              'b',
              () => on('a', () async {
                await insert('a', 1);
                begun.complete();
                await wait.future;
              }),
            ),
            throwsStateError,
          );
          await begun.future;
        }),
        throwsStateError,
      );
      await inner;
      wait.complete();
      expect(await ids('a'), isEmpty);
    });
  });

  group('work on a that b leaves behind', () {
    test('is waited for by a, not by b', () async {
      await on('a', () async {
        await on('b', () async {
          unawaited(insert('a', 1));
          unawaited(insert('b', 1));
        });
      });
      expect(await rows(), [
        [1],
        [1],
      ]);
    });

    test('also when it waits behind a savepoint of a', () async {
      await on('a', () async {
        final wait = Completer<void>();
        final savepoint = on('a', () async {
          await wait.future;
          await insert('a', 1);
        });
        await on('b', () async => unawaited(insert('a', 2)));
        wait.complete();
        await savepoint;
      });
      expect(await ids('a'), [1, 2]);
    });

    test('and that fails rolls a back; b has committed', () async {
      await expectLater(
        on('a', () async {
          await insert('a', 1);
          await on('b', () => insert('b', 1));
          await on('b', () async {
            await insert('b', 2);
            insert('a', 1).ignore();
          });
        }),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await rows(), [
        <Object?>[],
        [1, 2],
      ]);
    });

    test('and that fails while the body of a goes on is told there', () async {
      await expectLater(
        on('a', () async {
          await insert('a', 1);
          await on('b', () async => insert('a', 1).ignore());
          // Time for the answer, which nobody awaits.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await on('a', () => insert('a', 2));
        }),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await rows(), [isEmpty, isEmpty]);
    });

    test('and that fails rolls a back, also when b threw', () async {
      await expectLater(
        on('a', () async {
          await insert('a', 1);
          await expectLater(
            on('b', () async {
              insert('a', 1).ignore();
              throw const FormatException('b');
            }),
            throwsFormatException,
          );
          // Time for the answer, which nobody awaits.
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await rows(), [isEmpty, isEmpty]);
    });

    test('is the whole of it, also of an updateOrInsert', () async {
      await on('a', () async {
        final wait = Completer<void>();
        final savepoint = on('a', () async {
          await insert('a', 1);
          await wait.future;
        });
        await on('b', () async {
          final values = {'id': 2};
          final query = db.table(tables['a']!, connection: 'a');
          query.updateOrInsert(values).ignore();
          // What it writes is what it was called with.
          values['id'] = 3;
          query.from('no_such_table');
        });
        wait.complete();
        await savepoint;
      });
      expect(await ids('a'), [1, 2]);
    });

    test('but one the body of b awaited and caught is no failure', () async {
      await on('a', () async {
        await insert('a', 1);
        await on('b', () async {
          await expectLater(
            on('a', () => insert('a', 1)),
            throwsA(isA<UniqueConstraintViolationException>()),
          );
        });
        await insert('a', 2);
      });
      expect(await rows(), [
        [1, 2],
        isEmpty,
      ]);
    });

    test('and one on b that fails is no failure of a', () async {
      await on('a', () async {
        await insert('a', 1);
        await expectLater(
          on('b', () async {
            await insert('a', 2);
            await insert('b', 1);
            insert('b', 1).ignore();
            unawaited(insert('a', 3));
          }),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        await insert('a', 4);
      });
      expect(await rows(), [
        [1, 2, 3, 4],
        <Object?>[],
      ]);
    });

    test('held open for a, a waits for it', () async {
      final wait = Completer<void>();
      var ended = false;
      final whole = on('a', () async {
        await on('b', () async {
          unawaited(
            db.holdOpen(() async {
              await wait.future;
              await insert('a', 1);
            }, connection: 'a'),
          );
        });
      }).whenComplete(() => ended = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ended, isFalse);
      wait.complete();
      await whole;
      expect(await ids('a'), [1]);
    });
  });

  test('a time limit for the savepoint on a inside b', () async {
    await on('a', () async {
      await insert('a', 1);
      await on('b', () async {
        await insert('b', 1);
        await expectLater(
          on('a', () async {
            await insert('a', 2);
            await Completer<void>().future;
          }, timeout: const Duration(milliseconds: 50)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        await insert('a', 3);
      });
    });
    expect(await rows(), [
      [1, 3],
      [1],
    ]);
  });

  test('a lock in a database store on a is part of a', () async {
    await db.statement('DROP TABLE IF EXISTS nested_locks', null, 'a');
    await db.statement(
      'CREATE TABLE nested_locks '
          '(${db.dialectOf('a').isMySqlFamily ? '`key`' : '"key"'} '
          'VARCHAR(190) PRIMARY KEY, owner VARCHAR(190), expiration INTEGER)',
      null,
      'a',
    );
    addTearDown(
      () => db.statement('DROP TABLE IF EXISTS nested_locks', null, 'a'),
    );
    final store = DatabaseStore(db, connection: 'a', lockTable: 'nested_locks');
    await expectLater(
      on('a', () async {
        await on('b', () async {
          const ttl = Duration(seconds: 60);
          expect(await store.acquireLock('one', 'x', ttl), isTrue);
          expect(await store.acquireLock('one', 'y', ttl), isFalse);
        });
        throw const FormatException('a');
      }),
      throwsFormatException,
    );
    expect(
      await store.acquireLock('one', 'y', const Duration(seconds: 60)),
      isTrue,
    );
  });

  test('inside the wrapper of a test on a', () async {
    final ran = <String>[];
    await db.rollbackAfter(() async {
      await insert('a', 1);
      await on('b', () async {
        await insert('a', 2);
        expect(db.transactionLevel(), 1);
        expect(db.inApplicationTransaction, isFalse);
        await on('a', () async {
          expect(db.transactionLevel(), 2);
          expect(db.applicationTransactionLevel(), 1);
          await insert('a', 3);
          await db.afterCommit(() => ran.add('a'));
        });
        expect(ran, ['a']);
        await db.afterCommit(() => ran.add('b'));
        expect(ran, ['a']);
      });
      expect(ran, ['a', 'b']);
      expect(await ids('a'), [1, 2, 3]);
    });
    expect(await ids('a'), isEmpty);
  });

  test('a wrapper on each connection', () async {
    await db.rollbackAfter(
      () => db.rollbackAfter(() async {
        await on('a', () => insert('a', 1));
        await on('b', () => on('a', () => insert('a', 2)));
        await on('b', () => insert('b', 1));
        expect(await rows(), [
          [1, 2],
          [1],
        ]);
        await expectLater(
          db.rollbackAfter(() async {}, connection: 'a'),
          throwsStateError,
        );
      }, connection: 'b'),
      connection: 'a',
    );
    expect(await rows(), [isEmpty, isEmpty]);
  });

  test('branches that run at once keep to their own levels', () async {
    await on('a', () async {
      await Future.wait([
        on('b', () async {
          expect(levels(), (1, 1));
          await insert('a', 1);
          await on('a', () async {
            expect(levels(), (2, 1));
            await insert('a', 2);
            await Future<void>.delayed(const Duration(milliseconds: 5));
            await insert('b', 1);
          });
          expect(levels(), (1, 1));
        }),
        on('a', () async {
          expect(levels(), (2, 0));
          await insert('a', 3);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          throw const FormatException('this branch');
        }).then<void>((_) {}, onError: (Object _) {}),
        insert('a', 4),
        on('b', () async {
          await insert('b', 2);
          await insert('a', 5);
        }),
      ]);
      expect(levels(), (1, 0));
    });
    expect(await rows(), [
      [1, 2, 4, 5],
      [1, 2],
    ]);
  });

  group('an error of a inside b', () {
    /// A statement on a that fails as the loser of a deadlock does. SQLite
    /// has none of its own: null there.
    Future<void> Function()? deadlock() => switch (db.dialectOf('a')) {
      SqlDialect.postgres => () => db.unprepared(
        r"DO $$ BEGIN RAISE EXCEPTION 'lost' USING ERRCODE = '40P01'; END $$",
        'a',
      ),
      SqlDialect.mysql || SqlDialect.mariadb => () => db.unprepared(
        "SIGNAL SQLSTATE '40001' SET MYSQL_ERRNO = 1213",
        'a',
      ),
      _ => null,
    };

    test('is tried again by a, not by b', () async {
      final fail = deadlock();
      if (fail == null) {
        markTestSkipped('no deadlock on SQLite');
        return;
      }
      final begun = <String>[];
      await db.transaction(connection: 'a', attempts: 2, () async {
        begun.add('a');
        await db.transaction(connection: 'b', attempts: 3, () async {
          begun.add('b');
          if (begun.length < 3) {
            await fail();
          }
          await insert('a', 1);
          await insert('b', 1);
        });
      });
      expect(begun, ['a', 'b', 'a', 'b']);
      expect(await rows(), [
        [1],
        [1],
      ]);
    });

    /// An error of a that b would try again after, were it one of b.
    Future<Never> lost() async =>
        throw QueryException('a', 'x', const [], switch (db.dialectOf('b')) {
          SqlDialect.sqlite => SqliteException(
            extendedResultCode: 5,
            message: 'busy',
          ),
          _ => _Lost(),
        });

    test('is no reason for b to try again in the wrapper of a test', () async {
      for (final wrapped in ['a', 'b']) {
        var tries = 0;
        await expectLater(
          db.rollbackAfter(
            () => db.transaction(connection: 'b', attempts: 3, () {
              tries++;
              return lost();
            }),
            connection: wrapped,
          ),
          throwsA(isA<QueryException>()),
        );
        expect(tries, 1, reason: 'the wrapper is on $wrapped');
      }
    });

    test('the codes of PostgreSQL count only there', () async {
      var tries = 0;
      await expectLater(
        db.transaction(connection: 'b', attempts: 2, () async {
          tries++;
          throw QueryException('b', 'x', const [], _Lost());
        }),
        throwsA(isA<QueryException>()),
      );
      expect(tries, db.dialectOf('b') == SqlDialect.postgres ? 2 : 1);
    });

    test('nor without a transaction around it', () async {
      var tries = 0;
      await expectLater(
        db.transaction(connection: 'b', attempts: 3, () {
          tries++;
          return lost();
        }),
        throwsA(isA<QueryException>()),
      );
      expect(tries, 1);
    });
  });

  group('what the body of b began ends with b:', () {
    /// How the body of b is given up.
    final ways = <String, Future<void> Function(Future<void> Function() body)>{
      'its timeout': (body) =>
          on('b', body, timeout: const Duration(milliseconds: 100)),
      'a cancel': (body) {
        final token = CancellationToken();
        Timer(const Duration(milliseconds: 100), token.cancel);
        return token.run(() => on('b', body));
      },
    };
    final givenUp = throwsA(
      anyOf(
        isA<TransactionTimeoutException>(),
        isA<OperationCancelledException>(),
      ),
    );

    for (final MapEntry(key: name, value: giveUp) in ways.entries) {
      test('$name with an open savepoint on a', () async {
        final watch = Stopwatch()..start();
        await on('a', () async {
          await insert('a', 1);
          await expectLater(
            giveUp(
              () => on('a', () async {
                await insert('a', 2);
                await Completer<void>().future;
              }),
            ),
            givenUp,
          );
          await insert('a', 3);
          await on('a', () => insert('a', 4));
        });
        expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
        expect(await ids('a'), [1, 3, 4]);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('$name, and a returns at once', () async {
        await on('a', () async {
          await insert('a', 1);
          await expectLater(
            giveUp(
              () => Future.wait([
                // The second one waits for its turn.
                for (final id in [2, 3])
                  on('a', () async {
                    await insert('a', id);
                    await Completer<void>().future;
                  }),
              ]),
            ),
            givenUp,
          );
        });
        expect(await ids('a'), [1]);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('$name, with a > b > a > b', () async {
        await on('a', () async {
          await insert('a', 1);
          await expectLater(
            giveUp(
              () => on('a', () async {
                await insert('a', 2);
                await on('b', () async {
                  await insert('b', 1);
                  await insert('a', 3);
                  await Completer<void>().future;
                });
              }),
            ),
            givenUp,
          );
          await insert('a', 4);
        });
        expect(await rows(), [
          [1, 4],
          isEmpty,
        ]);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('$name, and its late work reaches no connection', () async {
        final wait = Completer<void>();
        final ended = Completer<void>();
        final refused = <Object>[];
        var callbacks = 0;
        await on('a', () async {
          await insert('a', 1);
          await expectLater(
            giveUp(() async {
              await wait.future;
              for (final work in <Future<void> Function()>[
                () => insert('a', 2),
                () => insert('b', 2),
                () => on('a', () => insert('a', 3)),
                () => on('b', () => insert('b', 3)),
                () => db.afterCommitOn('a', () => callbacks++),
                () async => db.afterRollbackOn('a', () => callbacks++),
              ]) {
                try {
                  await work();
                } on Object catch (error) {
                  refused.add(error);
                }
              }
              expect(levels(), (0, 0));
              ended.complete();
            }),
            givenUp,
          );
          wait.complete();
          await ended.future;
        });
        expect(refused, hasLength(6));
        expect(
          refused,
          everyElement(
            anyOf(
              isA<TransactionTimeoutException>(),
              isA<OperationCancelledException>(),
            ),
          ),
        );
        expect(callbacks, 0);
        expect(await rows(), [
          [1],
          isEmpty,
        ]);
      }, timeout: const Timeout(Duration(seconds: 20)));
    }

    for (final MapEntry(key: name, value: giveUp) in ways.entries) {
      test('$name, but not what it has to clean up', () async {
        final wait = Completer<void>();
        final ended = Completer<List<Object?>>();
        await expectLater(
          giveUp(() async {
            await insert('a', 1);
            await wait.future;
            final told = <Object?>[];
            for (final work in <Future<void> Function()>[
              // As a lock gives itself back, and a half made row goes.
              () => CancellationToken.uncancellable(
                () => db.table(tables['a']!, connection: 'a').delete(),
              ),
              () => CancellationToken.uncancellable(
                () => on('a', () => insert('a', 2)),
              ),
              // One that begins inside has a limit of its own.
              () => CancellationToken.uncancellable(
                () => on('a', () async {
                  await Future<void>.delayed(const Duration(milliseconds: 60));
                  await insert('b', 3);
                }, timeout: const Duration(milliseconds: 20)),
              ),
              () => insert('a', 4),
            ]) {
              told.add(
                await work().then<Object?>(
                  (_) => null,
                  onError: (Object error) => error,
                ),
              );
            }
            ended.complete(told);
          }),
          givenUp,
        );
        wait.complete();
        expect(await ended.future, [
          isNull,
          isNull,
          isA<TransactionTimeoutException>(),
          isNotNull,
        ]);
        // The one that was given up asks for its row on b later.
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(await rows(), [
          [2],
          isEmpty,
        ]);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('$name, and gives back the lock it took', () async {
        await db.statement('DROP TABLE IF EXISTS nested_locks', null, 'a');
        await db.statement(
          'CREATE TABLE nested_locks '
              '(${db.dialectOf('a').isMySqlFamily ? '`key`' : '"key"'} '
              'VARCHAR(190) PRIMARY KEY, owner VARCHAR(190), '
              'expiration INTEGER)',
          null,
          'a',
        );
        addTearDown(
          () => db.statement('DROP TABLE IF EXISTS nested_locks', null, 'a'),
        );
        final store = DatabaseStore(
          db,
          connection: 'a',
          lockTable: 'nested_locks',
        );
        Lock lock() => Lock(store, 'one', ttl: const Duration(hours: 1));
        final wait = Completer<void>();
        late Future<void> held;
        await expectLater(
          giveUp(() => held = lock().get(() => wait.future)),
          givenUp,
        );
        expect(await lock().acquire(), isFalse);
        wait.complete();
        await held;
        expect(await lock().acquire(), isTrue);
      }, timeout: const Timeout(Duration(seconds: 20)));

      test('$name, also in work that is not cancelled itself', () async {
        final wait = Completer<void>();
        final late = Completer<Object?>();
        await expectLater(
          CancellationToken.uncancellable(
            () => giveUp(() async {
              await wait.future;
              late.complete(
                await insert(
                  'a',
                  1,
                ).then<Object?>((_) => null, onError: (Object error) => error),
              );
            }),
          ),
          givenUp,
        );
        wait.complete();
        expect(await late.future, isNotNull);
        expect(await ids('a'), isEmpty);
      }, timeout: const Timeout(Duration(seconds: 20)));
    }

    test('a query on a that waits behind a savepoint is not sent', () async {
      late Future<void> waiting;
      await on('a', () async {
        await expectLater(
          on('b', () async {
            final begun = Completer<void>();
            unawaited(
              on('a', () async {
                begun.complete();
                await Completer<void>().future;
              }).then<void>((_) {}, onError: (Object _) {}),
            );
            await begun.future;
            waiting = expectLater(
              insert('a', 1),
              throwsA(isA<TransactionTimeoutException>()),
            );
            await waiting;
          }, timeout: const Duration(milliseconds: 100)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        await insert('a', 2);
      });
      await waiting;
      expect(await ids('a'), [2]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('the level of a, given up, takes the savepoint on b', () async {
      await on('a', () async {
        await on('b', () async {
          await insert('b', 1);
          await expectLater(
            on('a', () async {
              await insert('a', 1);
              await on('b', () async {
                await insert('b', 2);
                await Completer<void>().future;
              });
            }, timeout: const Duration(milliseconds: 100)),
            throwsA(isA<TransactionTimeoutException>()),
          );
          await insert('b', 3);
        });
        await insert('a', 2);
      });
      expect(await rows(), [
        [2],
        [1, 3],
      ]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('work held open for a is refused, and no failure of a', () async {
      Object? told;
      await on('a', () async {
        await expectLater(
          on('b', () async {
            final begun = Completer<void>();
            on('a', () async {
              begun.complete();
              await Completer<void>().future;
            }).ignore();
            await begun.future;
            // As a dispatch that nobody awaits.
            unawaited(
              db
                  .holdOpen(
                    () => insert('a', 1),
                    connection: 'a',
                    unheard: () => true,
                  )
                  .then<void>((_) {}, onError: (Object error) => told = error),
            );
            await Completer<void>().future;
          }, timeout: const Duration(milliseconds: 100)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        await insert('a', 2);
      });
      expect(told, isA<TransactionTimeoutException>());
      expect(await ids('a'), [2]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a query that waits for a connection is not sent', () async {
      final hold = Completer<void>();
      // Every connection of a, whatever its pool.
      final others = [for (var i = 0; i < 3; i++) on('a', () => hold.future)];
      late Future<void> waiting;
      late Future<void> begins;
      var begun = false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await expectLater(
        on('b', () async {
          waiting = expectLater(
            insert('a', 1),
            throwsA(isA<TransactionTimeoutException>()),
          );
          begins = expectLater(
            on('a', () async {
              begun = true;
              await insert('a', 2);
            }),
            throwsA(isA<TransactionTimeoutException>()),
          );
          await waiting;
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      hold.complete();
      await Future.wait(others);
      await waiting;
      await begins;
      expect(begun, isFalse);
      expect(await ids('a'), isEmpty);
      // Its connection went back to the pool.
      await Future.wait([for (var id = 3; id < 9; id++) insert('a', id)]);
      expect(await ids('a'), [3, 4, 5, 6, 7, 8]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a query that something else held back is not sent', () async {
      final hold = Completer<void>();
      addTearDown(
        db.obstruct(
          (name, {required holdsConnection}) =>
              name == 'a' ? hold.future : Future.value(),
        ),
      );
      String sql(int id) => 'INSERT INTO ${tables['a']} (id) VALUES ($id)';
      final executor = await db.executor('a');
      late List<Future<void>> held;
      await expectLater(
        on('b', () async {
          held = [
            for (final query in <Future<void> Function()>[
              () => insert('a', 1),
              () => db.statement(sql(2), null, 'a'),
              () => db.unprepared(sql(3), 'a'),
              () => db.table(tables['a']!).insertGetId({'id': 4}),
              () => executor.execute(sql(5)),
              () => executor.select('SELECT 1'),
              () => executor.insertGetId(sql(6)),
            ])
              expectLater(query(), throwsA(isA<TransactionTimeoutException>())),
          ];
          await Completer<void>().future;
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      hold.complete();
      await Future.wait(held);
      expect(await ids('a'), isEmpty);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('an executor from before that asks again is not heard', () async {
      final ended = Completer<void>();
      late Future<void> late;
      await expectLater(
        on('b', () async {
          final executor = await db.executor('a');
          late = expectLater(
            ended.future.then(
              (_) => executor.execute(
                'INSERT INTO ${tables['a']} (id) VALUES (1)',
              ),
            ),
            throwsA(isA<TransactionTimeoutException>()),
          );
          await Completer<void>().future;
        }, timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      ended.complete();
      await late;
      expect(await ids('a'), isEmpty);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a broken savepoint on a whose body hangs', () async {
      await expectLater(
        on('a', () async {
          await insert('a', 1);
          await expectLater(
            on('b', () async {
              await insert('b', 1);
              await on('a', () async {
                await expectLater(
                  on('a', () async {
                    await db.unprepared('ROLLBACK', 'a');
                    throw const FormatException('the savepoint');
                  }),
                  throwsFormatException,
                );
                await Completer<void>().future;
              });
            }, timeout: const Duration(milliseconds: 100)),
            throwsA(isA<TransactionTimeoutException>()),
          );
        }),
        throwsStateError,
      );
      expect(await rows(), [isEmpty, isEmpty]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('a rollback callback that writes on b is not undone with b', () async {
      // The turns of the event loop from the callback before it to the cancel:
      // in some, b has ended for the body but not yet in the database.
      for (var turns = 0; turns < 16; turns++) {
        final token = CancellationToken();
        final done = Completer<bool>();
        Future<void> cancel() async {
          for (var turn = 0; turn < turns; turn++) {
            await null;
          }
          token.cancel();
        }

        await on('a', () async {
          await token
              .run(
                () => on('b', () async {
                  await insert('b', 100 + turns);
                  await on('a', () async {
                    db
                      ..afterRollback(() => unawaited(cancel()))
                      ..afterRollback(() async {
                        final isAfter = token.isCancelled;
                        try {
                          await insert('b', turns);
                          done.complete(isAfter);
                        } on Object {
                          done.complete(false);
                        }
                      });
                    throw const FormatException('the savepoint');
                  });
                }),
              )
              .then<void>((_) {}, onError: (Object _) {});
          await insert('a', turns);
        });
        if (await done.future) {
          expect(await ids('b'), contains(turns), reason: '$turns turns');
        }
        expect(await ids('b'), isNot(contains(100 + turns)));
        expect(await ids('a'), contains(turns));
      }
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('by an error, with an open savepoint on a', () async {
      Object? told;
      await on('a', () async {
        await insert('a', 1);
        await expectLater(
          on('b', () async {
            final begun = Completer<void>();
            unawaited(
              on('a', () async {
                await insert('a', 2);
                begun.complete();
                await Completer<void>().future;
              }).then<void>((_) {}, onError: (Object error) => told = error),
            );
            await begun.future;
            throw const FormatException('b');
          }),
          throwsFormatException,
        );
        await insert('a', 3);
      });
      expect(told, isStateError);
      expect(await ids('a'), [1, 3]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    for (final fails in [false, true]) {
      test('as soon as the savepoint on a begins, '
          '${fails ? 'by an error' : 'by returning'}', () async {
        Object? told;
        await on('a', () async {
          await insert('a', 1);
          late Future<void> left;
          final b = on('b', () {
            // Sync: the body of b is through while that of the savepoint is
            // still being called.
            final through = Completer<void>.sync();
            left = on('a', () {
              fails
                  ? through.completeError(const FormatException('b'))
                  : through.complete();
              return Completer<void>().future;
            }).then((_) {}, onError: (Object error) => told = error);
            return through.future;
          });
          await (fails ? expectLater(b, throwsFormatException) : b);
          await left;
          await insert('a', 3);
        });
        expect(told, isStateError);
        expect(await ids('a'), [1, 3]);
      }, timeout: const Timeout(Duration(seconds: 20)));
    }

    test('by returning, also while b still waits for its own work', () async {
      final told = <Object>[];
      var begun = 0;
      await on('a', () async {
        await insert('a', 1);
        final first = Completer<void>();
        final through = Completer<void>();
        final work = Completer<void>();
        final returned = Completer<void>();
        late Future<void> left;
        final b = on('b', () async {
          left = Future.wait([
            // The second one waits for its turn.
            for (final id in [2, 3])
              on('a', () async {
                await insert('a', id);
                if (begun++ == 0) {
                  first.complete();
                }
                await through.future;
              }).then((_) {}, onError: told.add),
          ]);
          await first.future;
          // As an `updateOrInsert` that nobody awaits.
          unawaited(db.holdOpen(() => work.future, connection: 'b'));
          await insert('b', 1);
          returned.complete();
        });
        // The body of b has returned long since when that of the savepoint
        // does.
        await Future.any<void>([returned.future, b]);
        await pumpEventQueue();
        through.complete();
        await left;
        work.complete();
        await b;
        await insert('a', 4);
      });
      expect(told, [isStateError, isStateError]);
      expect(begun, 1);
      expect(await rows(), [
        [1, 4],
        [1],
      ]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('by returning: none begins while b waits for its own work', () async {
      late Future<void> late;
      await on('a', () async {
        final returned = Completer<void>();
        final after = Completer<void>();
        final work = Completer<void>();
        final b = on('b', () async {
          late = after.future.then((_) => on('a', () => insert('a', 1)));
          late.ignore();
          unawaited(db.holdOpen(() => work.future, connection: 'b'));
          returned.complete();
        });
        await Future.any<void>([returned.future, b]);
        await pumpEventQueue();
        after.complete();
        await late.then((_) {}, onError: (_) {});
        work.complete();
        await b;
        await insert('a', 2);
      });
      await expectLater(late, throwsStateError);
      expect(await ids('a'), [2]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('by returning, but not what b itself waits for', () async {
      await on('a', () async {
        await on('b', () async {
          final work = Completer<void>();
          for (final (id, connection) in [(1, 'a'), (2, 'b')]) {
            unawaited(
              db.holdOpen(connection: connection, () async {
                await work.future;
                await on('a', () async {
                  await insert('a', id);
                  await Future<void>.delayed(const Duration(milliseconds: 20));
                });
              }),
            );
          }
          Timer(const Duration(milliseconds: 20), work.complete);
        });
      });
      expect(await ids('a'), [1, 2]);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('by returning: late work on a throws', () async {
      await on('a', () async {
        final wait = Completer<void>();
        late Future<void> late;
        await on('b', () async {
          late = wait.future.then((_) async {
            expect(levels(), (0, 0));
            await expectLater(insert('b', 1), throwsStateError);
            await expectLater(insert('a', 1), throwsStateError);
            await expectLater(on('a', () => insert('a', 2)), throwsStateError);
          });
        });
        wait.complete();
        await late;
        await insert('a', 3);
      });
      expect(await rows(), [
        [3],
        <Object?>[],
      ]);
    });
  });
}

/// A deadlock as PostgreSQL tells it.
final class _Lost implements pg.ServerException {
  @override
  String get code => '40P01';

  @override
  Object? noSuchMethod(Invocation invocation) => null;

  @override
  String toString() => 'lost';
}

/// [inner], whose statements in a transaction are noted in [log], whose
/// `COMMIT` takes until [commits], and whose `SAVEPOINT` is answered at
/// [savepoints].
final class _LoggedDriver implements DatabaseDriver {
  _LoggedDriver(this.inner, this.log, [this.commits, this.savepoints]);
  final SqliteDriver inner;
  final List<String> log;
  final Future<void>? commits;
  final Future<void>? savepoints;

  /// What each transaction ends with, though it has committed.
  Exception? lost;

  @override
  SqlDialect get dialect => inner.dialect;
  @override
  String get name => inner.name;
  @override
  bool get isConnected => inner.isConnected;
  @override
  Future<void> connect() => inner.connect();
  @override
  Future<void> close() => inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => inner.select(sql, bindings);
  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    log.add('$name $sql');
    final done = await inner.execute(sql, bindings);
    if (sql.startsWith('SAVEPOINT')) {
      await savepoints;
    }
    return done;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => inner.insertGetId(sql, bindings);
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) => inner
      .transaction((_) async {
        final result = await body(this);
        await commits;
        return result;
      })
      .then((result) => lost == null ? result : throw lost!);
}

final class _NoAnswer implements UnknownCommitException {
  @override
  Object get cause => 'the network';
}

ConnectionConfig sqliteFile(String path) =>
    ConnectionConfig(driver: 'sqlite', database: path);

ConnectionConfig postgresAt(String url, {required int pool}) {
  final config = postgresFromUrl(url, pool: pool).config;
  return config.connections[config.defaultConnection]!;
}

DatabaseManager twoConnections(
  ConnectionConfig a,
  ConnectionConfig b, {
  Map<String, DatabaseDriverFactory> drivers = const {},
}) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'a', connections: {'a': a, 'b': b}),
  drivers: drivers,
);

/// A new SQLite file, deleted after the test.
ConnectionConfig newSqliteFile() {
  final dir = Directory.systemTemp.createTempSync('nested_');
  addTearDown(() => dir.delete(recursive: true));
  return sqliteFile('${dir.path}/db.sqlite');
}

void main() {
  group(
    'two SQLite files',
    () => nestedConnectionTests(
      () => twoConnections(newSqliteFile(), newSqliteFile()),
    ),
  );

  test(
    'a savepoint is not released once the body that began it ended',
    () async {
      // The turns of the event loop between the two: any number.
      for (var turns = 0; turns < 12; turns++) {
        final log = <String>[];
        final db = twoConnections(
          newSqliteFile(),
          newSqliteFile(),
          drivers: {
            'sqlite': (name, config) =>
                _LoggedDriver(SqliteDriver.fromConfig(name, config), log),
          },
        );
        addTearDown(db.closeAll);
        final token = CancellationToken();
        await db.transaction(connection: 'a', () async {
          final through = Completer<void>();
          final savepoint = Completer<void>();
          final b = token.run(
            () => db.transaction(connection: 'b', () async {
              db
                  .transaction(connection: 'a', () => through.future)
                  .whenComplete(savepoint.complete)
                  .ignore();
              await Completer<void>().future;
            }),
          );
          while (!log.any((sql) => sql.startsWith('a SAVEPOINT'))) {
            await Future<void>.delayed(Duration.zero);
          }
          through.complete();
          for (var turn = 0; turn < turns; turn++) {
            await null;
          }
          final released = log.any((sql) => sql.startsWith('a RELEASE'));
          log.clear();
          token.cancel();
          await expectLater(b, throwsA(isA<OperationCancelledException>()));
          await savepoint.future;
          expect(
            log.where((sql) => sql.startsWith('a ')),
            released ? isEmpty : [startsWith('a ROLLBACK TO')],
            reason: 'after $turns turns',
          );
        });
      }
    },
  );

  test('no body is called once the level around it has ended', () async {
    final savepoint = Completer<void>();
    final db = twoConnections(
      newSqliteFile(),
      newSqliteFile(),
      drivers: {
        'sqlite': (name, config) => _LoggedDriver(
          SqliteDriver.fromConfig(name, config),
          [],
          null,
          savepoint.future,
        ),
      },
    );
    addTearDown(db.closeAll);
    var called = false;
    late Future<void> b;
    await expectLater(
      db.transaction(
        connection: 'a',
        timeout: const Duration(milliseconds: 50),
        () {
          b = db.transaction(
            connection: 'b',
            () => db.transaction(connection: 'a', () {
              called = true;
              return Completer<void>().future;
            }),
          );
          return b;
        },
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    // The answer to the SAVEPOINT of a comes now.
    savepoint.complete();
    await expectLater(b, throwsA(isA<TransactionTimeoutException>()));
    expect(called, isFalse);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('the second try of an insertGetId is not sent for a body that was '
      'given up', () async {
    final db = twoConnections(newSqliteFile(), newSqliteFile());
    addTearDown(db.closeAll);
    await db.statement(
      'CREATE TABLE items (uid INTEGER PRIMARY KEY, name TEXT)',
    );
    // Held back: the question for the key (1), or the insert after it (2).
    for (final at in [1, 2]) {
      final hold = Completer<void>();
      var queries = 0;
      final remove = db.obstruct(
        (name, {required holdsConnection}) =>
            name == 'a' && queries++ == at ? hold.future : Future.value(),
      );
      late Future<void> id;
      await expectLater(
        db.transaction(
          connection: 'b',
          timeout: const Duration(milliseconds: 50),
          () async {
            id = expectLater(
              db.table('items').insertGetId({'name': 'x'}),
              throwsA(isA<TransactionTimeoutException>()),
            );
            await Completer<void>().future;
          },
        ),
        throwsA(isA<TransactionTimeoutException>()),
      );
      hold.complete();
      await id;
      remove();
      expect(await db.table('items').count(), 0, reason: 'query $at');
    }
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a rollback callback at once steps out of b while b commits', () async {
    final commits = Completer<void>();
    final db = twoConnections(
      newSqliteFile(),
      newSqliteFile(),
      drivers: {
        'sqlite': (name, config) => _LoggedDriver(
          SqliteDriver.fromConfig(name, config),
          [],
          name == 'b' ? commits.future : null,
        ),
      },
    );
    addTearDown(db.closeAll);
    await db.statement('CREATE TABLE rows_a (id INTEGER)');
    Object? failure;
    await db.transaction(connection: 'a', () async {
      final b = db.transaction(connection: 'b', () async {
        final begun = Completer<void>();
        db.transaction(connection: 'a', () async {
          db.afterRollbackAtOnce(() async {
            try {
              await db.table('rows_a').insert({'id': 1});
            } on Object catch (error) {
              failure = error;
            }
            commits.complete();
          });
          begun.complete();
          await Completer<void>().future;
        }).ignore();
        await begun.future;
      });
      await b;
    });
    expect(failure, isNull);
    expect(await db.table('rows_a').count(), 1);
  });

  group('work that a body left behind, while the COMMIT of b is under '
      'way,', () {
    late DatabaseManager db;
    late Completer<void> commits;
    late Completer<void> goesOn;
    late List<String> seen;
    late Future<void> work;
    setUp(() {
      commits = Completer<void>();
      goesOn = Completer<void>();
      seen = [];
      db = twoConnections(
        newSqliteFile(),
        newSqliteFile(),
        drivers: {
          'sqlite': (name, config) => _LoggedDriver(
            SqliteDriver.fromConfig(name, config),
            [],
            name == 'b' ? commits.future : null,
          ),
        },
      );
      addTearDown(db.closeAll);
    });

    /// A transaction on b that leaves work for each of [names] behind.
    Future<void> leaving(List<String> names) =>
        db.transaction(connection: 'b', () async {
          work = goesOn.future.then((_) async {
            for (final name in names) {
              await DatabaseManager.afterwards(
                () => seen.add(name),
                queries: [(db, name)],
              );
            }
          });
        });

    test('waits for that when it is for b, not when it is for a', () async {
      final b = leaving(['b', 'a']);
      await pumpEventQueue();
      goesOn.complete();
      await work;
      expect(seen, ['a']);
      commits.complete();
      await b;
      expect(seen, ['a', 'b']);
    });

    test('does not wait when it is for a and the transaction there, around b, '
        'is over', () async {
      await expectLater(
        db.transaction(
          connection: 'a',
          timeout: const Duration(milliseconds: 50),
          () => leaving(['a']),
        ),
        throwsA(isA<TransactionTimeoutException>()),
      );
      goesOn.complete();
      await work;
      expect(seen, ['a']);
      commits.complete();
    });
  });

  for (final waits in [true, false]) {
    test('a COMMIT of b without an answer is no reason to run a again, and a '
        'is known to be rolled back, when it '
        '${waits ? 'waits for b' : 'leaves b behind'}', () async {
      final driver = _LoggedDriver(SqliteDriver(path: ':memory:'), []);
      final db = twoConnections(
        newSqliteFile(),
        const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        drivers: {
          'sqlite': (name, config) => name == 'b'
              ? driver
              : SqliteDriver(path: config.database, name: name),
        },
      );
      addTearDown(db.closeAll);
      await db.statement('CREATE TABLE rows_a (id INTEGER)');
      await db.statement('CREATE TABLE rows_b (id INTEGER)', null, 'b');
      driver.lost = _NoAnswer();
      final log = <String>[];
      void tell(String name) => log.add(
        '$name: ${DatabaseManager.isRollbackUnknown ? 'unknown' : 'undone'}',
      );
      await expectLater(
        db.transaction(connection: 'a', attempts: 3, () async {
          log.add('a');
          db.afterRollback(() => tell('a'));
          await db.table('rows_a').insert({'id': 1});
          Future<void> b() =>
              db.transaction(connection: 'b', attempts: 3, () async {
                log.add('b');
                db.afterRollback(() => tell('b'));
                await db.table('rows_b', connection: 'b').insert({'id': 1});
              });
          if (waits) {
            await b();
          } else {
            // As a dispatch without `await` does.
            db.holdOpen(b, connection: 'a', unheard: () => true).ignore();
          }
        }),
        throwsA(isA<Exception>()),
      );
      expect(log, ['a', 'b', 'b: unknown', 'a: undone']);
      expect(await db.table('rows_a').count(), 0);
      expect(await db.table('rows_b', connection: 'b').count(), 1);
    });
  }

  test('a transaction that cannot begin is tried again there only', () async {
    final file = newSqliteFile();
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'a',
        connections: {
          'a': newSqliteFile(),
          'b': newSqliteFile(),
          'c': ConnectionConfig(
            driver: 'sqlite',
            database: file.database,
            options: const {'busy_timeout': 0},
          ),
        },
      ),
    );
    addTearDown(db.closeAll);
    await db.statement('CREATE TABLE rows_a (id INTEGER)');
    await db.statement('CREATE TABLE rows_c (id INTEGER)', null, 'c');
    final other = sqlite3.open(file.database)..execute('BEGIN IMMEDIATE');
    addTearDown(other.close);
    for (final around in [true, false]) {
      var tries = 0;
      Future<void> b() =>
          db.transaction(connection: 'b', attempts: 3, () async {
            tries++;
            if (around) {
              await db.table('rows_a').insert({'id': tries});
            }
            await db.transaction(() async {}, connection: 'c');
          });
      await db.transaction(() async {
        await expectLater(
          around ? b() : DatabaseManager.outsideTransactions.run(b),
          throwsA(isA<Exception>()),
        );
      });
      expect(tries, 1, reason: 'inside a: $around');
    }
    expect(await db.table('rows_a').count(), 1);
    // By itself it is tried as often as it says.
    var waits = 0;
    db.listenTransactions((_) => waits++);
    Timer(const Duration(milliseconds: 20), () => other.execute('ROLLBACK'));
    await db.transaction(() async {}, connection: 'c', attempts: 10);
    expect(waits, 2);
  });
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    for (final pool in [1, 3]) {
      group(
        'two PostgreSQL connections, pools of $pool',
        () => nestedConnectionTests(
          () => twoConnections(
            postgresAt(url, pool: pool),
            postgresAt(url, pool: pool),
          ),
        ),
        tags: 'integration',
      );
    }
    group(
      'PostgreSQL and SQLite',
      () => nestedConnectionTests(
        () => twoConnections(postgresAt(url, pool: 1), newSqliteFile()),
      ),
      tags: 'integration',
    );
    group(
      'SQLite and PostgreSQL',
      () => nestedConnectionTests(
        () => twoConnections(newSqliteFile(), postgresAt(url, pool: 1)),
      ),
      tags: 'integration',
    );
  }
}
