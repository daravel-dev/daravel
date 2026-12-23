import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A value no driver can send.
final class _Unsendable {}

/// Statements that the body of a transaction starts and does not wait for:
/// success has all of them, and when one fails nothing is kept. The same in a
/// nested transaction, for its own statements.
void leftStatementTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['left_rows']);
    addTearDown(() => schema.dropIfExists('left_rows'));
    await schema.create('left_rows', (t) => t.integer('id').primary());
  });

  Future<int> insert(Object id) => db.table('left_rows').insert({'id': id});
  Future<List<Object?>> ids() async =>
      await db.table('left_rows').orderBy('id').pluck('id') as List<Object?>;

  /// Starts them, and tells what each ended with.
  List<Future<void>> leave(List<Object> ids, List<Object> failed) => [
    for (final id in ids)
      insert(id).then<void>((_) {}, onError: (Object e) => failed.add(e)),
  ];

  final cases = {
    'one that fails between others': [1, 1, 2],
    'a value that cannot be sent between others': [1, _Unsendable(), 2],
    'a value that cannot be sent first': [_Unsendable(), 1],
    'the last one': [1, 2, 2],
  };
  for (final MapEntry(key: name, value: values) in cases.entries) {
    for (final nested in [false, true]) {
      test('$name, ${nested ? 'nested' : 'flat'}: nothing is kept', () async {
        final failed = <Object>[];
        final left = <Future<void>>[];
        Future<void> body() async => left.addAll(leave(values, failed));
        await expectLater(
          db.transaction(() => nested ? db.transaction(body) : body()),
          throwsA(isNot(isA<StateError>())),
        );
        await Future.wait(left);
        expect(failed, isNotEmpty);
        expect(await ids(), isEmpty);
      });
    }
  }

  for (final nested in [false, true]) {
    test('all go well, ${nested ? 'nested' : 'flat'}: all are kept', () async {
      final failed = <Object>[];
      Future<void> body() async => leave([1, 7, 2], failed);
      await db.transaction(() => nested ? db.transaction(body) : body());
      expect(failed, isEmpty);
      expect(await ids(), [1, 2, 7]);
    });
  }

  test('the error is the one of the query, with its SQL', () async {
    for (final nested in [false, true]) {
      Future<void> body() async => leave([1, 1], []);
      await expectLater(
        db.transaction(() => nested ? db.transaction(body) : body()),
        throwsA(
          isA<UniqueConstraintViolationException>()
              .having((e) => e.sql, 'sql', contains('left_rows'))
              .having((e) => e.bindings, 'bindings', [1]),
        ),
      );
    }
  });

  test(
    'a body that waits for the failing one and catches it goes on',
    () async {
      for (final (row, value) in [(1, _Unsendable()), (2, 1)]) {
        await db.transaction(() async {
          await insert(row);
          await db.transaction(() async {
            try {
              // On PostgreSQL a refused statement ends its savepoint.
              await db.transaction(() => insert(value));
            } on Object {
              // And returns at once.
            }
          });
        });
      }
      await db.transaction(() async {
        try {
          await insert(_Unsendable());
        } on Object {
          // Never sent: the transaction is as it was.
        }
      });
      expect(await ids(), [1, 2]);
    },
  );

  test(
    'the level above catches the error of a nested one and goes on',
    () async {
      await db.transaction(() async {
        await insert(1);
        await expectLater(
          db.transaction(() async => leave([2, _Unsendable(), 3], [])),
          throwsA(anything),
        );
        await insert(4);
      });
      expect(await ids(), [1, 4]);
    },
  );

  test('a query of the level above that fails beside a nested one is no '
      'failure of that', () async {
    await db.transaction(() async {
      final beside = expectLater(insert(_Unsendable()), throwsA(anything));
      await Future.wait([
        db.transaction(() async {
          await insert(1);
          await insert(2);
        }),
        beside,
      ]);
    });
    expect(await ids(), [1, 2]);
  });

  test('three levels: each has its own', () async {
    await db.transaction(() async {
      await insert(1);
      await db.transaction(() async {
        await insert(2);
        await expectLater(
          db.transaction(() async => leave([3, 3], [])),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        await insert(4);
      });
    });
    expect(await ids(), [1, 2, 4]);
  });

  test('what a body left behind asks for later is refused', () async {
    final late = Completer<Object>();
    await db.transaction(() async {
      unawaited(
        insert(1).then<void>((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          try {
            await insert(2);
            late.complete('it ran');
          } on Object catch (error) {
            late.complete(error);
          }
        }),
      );
    });
    expect(await late.future, isA<StateError>());
    expect(await ids(), [1]);
  });

  test('what goes on from one of them is kept too, or nothing', () async {
    for (final nested in [false, true]) {
      await db.table('left_rows').delete();
      Future<void> body(Object last) async {
        unawaited(
          insert(1)
              .then((_) => insert(2))
              .then((_) => insert(last))
              .then<void>((_) {}, onError: (_) {}),
        );
        unawaited(
          db
              .table('left_rows')
              .updateOrInsert({'id': 7}, const {})
              .then<void>((_) {}, onError: (_) {}),
        );
      }

      Future<void> run(Object last) => db.transaction(
        () => nested ? db.transaction(() => body(last)) : body(last),
      );
      await expectLater(run(2), throwsA(isA<QueryException>()));
      expect(await ids(), isEmpty);
      await run(3);
      expect(await ids(), [1, 2, 3, 7]);
    }
  });

  test('a rollback callback registered late runs while the level above '
      'still waits', () async {
    final cleaned = Completer<Object?>();
    await db.transaction(() async {
      late final Future<void> left;
      await expectLater(
        db.transaction<void>(() async {
          left = Future<void>.delayed(Duration.zero, () {
            db.afterRollback(() async {
              try {
                await insert(9);
                cleaned.complete(null);
              } on Object catch (error) {
                cleaned.complete(error);
              }
            });
          });
          throw StateError('mine');
        }),
        throwsStateError,
      );
      unawaited(db.holdOpen(() => cleaned.future));
      unawaited(left);
    });
    expect(await cleaned.future, isNull);
    expect(await ids(), [9]);
  });

  test('one that fails while the level waits for work of the framework counts '
      'too', () async {
    for (final nested in [false, true]) {
      Future<void> body() async {
        leave([1, 1], []);
        // The lock of a unique job, say.
        unawaited(
          db.holdOpen(
            () => Future<void>.delayed(const Duration(milliseconds: 60)),
          ),
        );
      }

      await expectLater(
        db.transaction(() => nested ? db.transaction(body) : body()),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await ids(), isEmpty);
    }
  });

  test('one behind a savepoint that never ends is not waited for', () async {
    final sent = <Future<void>>[];
    await expectLater(
      db
          .transaction(() async {
            final first = insert(1);
            sent.add(
              first.then((_) {
                unawaited(
                  db
                      .transaction(() => Completer<void>().future)
                      .onError((_, _) {}),
                );
                insert(99).ignore();
              }),
            );
            for (var i = 2; i < 40; i++) {
              sent.add(insert(i));
            }
            for (final one in sent) {
              one.ignore();
            }
          })
          .timeout(const Duration(seconds: 5)),
      throwsStateError,
    );
    expect(await ids(), isEmpty);
  });

  test('but one that never ends fails the transaction', () async {
    final limit = DatabaseManager.callbackWaitLimit;
    DatabaseManager.callbackWaitLimit = const Duration(milliseconds: 200);
    addTearDown(() => DatabaseManager.callbackWaitLimit = limit);
    final ended = Completer<void>();
    Future<void> forEver() async {
      try {
        for (var id = 1; ; id++) {
          await insert(id);
        }
      } on Object {
        if (!ended.isCompleted) {
          ended.complete();
        }
      }
    }

    await expectLater(
      db.transaction(() async {
        // Two, so that one of them is always under way.
        unawaited(forEver());
        unawaited(() async {
          try {
            while (true) {
              await db.select('SELECT 1 AS x');
            }
          } on Object {
            // Refused in the end.
          }
        }());
      }),
      throwsStateError,
    );
    await ended.future;
    expect(await ids(), isEmpty);
  });
}

/// A driver from outside: it knows nothing of the levels of the manager, sends
/// what it is given in its turn and goes on after an error, as MySQL does.
final class _ForeignDriver implements DatabaseDriver {
  final List<String> sent = [];
  Future<void> _turn = Future.value();

  @override
  SqlDialect get dialect => SqlDialect.mysql;
  @override
  String get name => 'main';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) {
    final answer = _turn.then((_) async {
      sent.add(sql);
      await Future<void>.delayed(const Duration(milliseconds: 1));
      if (sql == 'bad') {
        throw const FormatException('bad');
      }
      return 1;
    });
    _turn = answer.then((_) {}, onError: (_) {});
    return answer;
  }

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    await execute('BEGIN');
    try {
      final result = await body(this);
      await execute('COMMIT');
      return result;
    } catch (_) {
      await execute('ROLLBACK');
      rethrow;
    }
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  forEachDatabase(leftStatementTests);

  test('a driver that does not know of them is rolled back too', () async {
    for (final nested in [false, true]) {
      final driver = _ForeignDriver();
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'main',
          connections: {'main': ConnectionConfig(driver: 'f', database: 'x')},
        ),
        drivers: {'f': (_, _) => driver},
      );
      Future<void> run(List<String> statements) {
        Future<void> body() async {
          for (final sql in statements) {
            db.statement(sql).ignore();
          }
        }

        return db.transaction(() => nested ? db.transaction(body) : body());
      }

      await run(['one', 'two']);
      expect(driver.sent, [
        'BEGIN',
        if (nested) 'SAVEPOINT daravel_sp_2',
        'one',
        'two',
        if (nested) 'RELEASE SAVEPOINT daravel_sp_2',
        'COMMIT',
      ]);
      driver.sent.clear();
      await expectLater(
        run(['one', 'bad', 'two']),
        throwsA(
          isA<QueryException>().having(
            (e) => e.previous,
            'previous',
            isFormatException,
          ),
        ),
      );
      expect(driver.sent, [
        'BEGIN',
        if (nested) 'SAVEPOINT daravel_sp_2',
        'one',
        'bad',
        'two',
        if (nested) 'ROLLBACK TO SAVEPOINT daravel_sp_2',
        'ROLLBACK',
      ]);
    }
  });
}
