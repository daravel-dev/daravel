import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// `DB.transaction(timeout:)` (ACT-05): a body still running when the
/// timeout passes is given up. Its writes roll back, the connection goes
/// back to the pool, the call throws [TransactionTimeoutException], and the
/// body's later queries throw it too instead of running.
void main() {
  forEachDatabase(transactionTimeoutTests);

  test('a timeout must be positive', () {
    final db = sqliteInMemory();
    for (final bad in [Duration.zero, const Duration(seconds: -1)]) {
      expect(
        () => db.transaction(() async {}, timeout: bad),
        throwsArgumentError,
      );
    }
  });
}

/// The timeout suite, also run on MySQL and MariaDB by
/// daravel_mysql/test/orm_matrix_test.dart.
void transactionTimeoutTests(DatabaseOpener open) {
  const timeout = Duration(milliseconds: 150);

  late DatabaseManager db;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, const ['tt_items']);
    await schema.create('tt_items', (table) {
      table.id();
      table.string('name');
    });
  });
  tearDown(() async {
    await (await freshSchema(db, const ['tt_items'])).dropIfExists('tt_items');
    await db.closeAll();
  });

  Future<List<String>> names() async => [
    for (final row in await db.table('tt_items').orderBy('id').get())
      row['name']! as String,
  ];

  test('what waits behind a nested call that hangs fails at the timeout, '
      'not when that one ends', () async {
    final limit = _HeldLimit(timeout);
    final hung = Completer<void>();
    final opened = Completer<void>();
    final waiting = Completer<List<Future<void>>>();
    final ended = expectLater(
      limit.of(
        () => db.transaction(() async {
          final open = db.transaction(() {
            opened.complete();
            return hung.future;
          })..ignore();
          final query = db.table('tt_items').insert({'name': 'query'})
            ..ignore();
          // Until it waits, behind the hanging call and nothing else.
          await opened.future;
          final nested = db.transaction(
            () => db.table('tt_items').insert({'name': 'nested'}),
          )..ignore();
          waiting.complete([query, nested]);
          await open;
        }, timeout: timeout),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    final calls = await waiting.future;
    await pumpEventQueue();
    limit.pass();
    await ended;
    for (final call in calls) {
      // Else it is the test that ends: nothing lets the nested call go on.
      await expectLater(call, throwsA(isA<TransactionTimeoutException>()));
    }
    hung.complete();
    expect(await names(), isEmpty);
  });

  test('a body past the timeout rolls back and throws', () async {
    final limit = _HeldLimit(timeout);
    final hangs = Completer<void>();
    final external = Completer<void>();
    final late = Completer<Object>();
    final ended = expectLater(
      limit.of(
        () => db.transaction(() async {
          await db.table('tt_items').insert({'name': 'lost'});
          // An external call that hangs, holding the transaction open.
          hangs.complete();
          await external.future;
          try {
            await db.table('tt_items').insert({'name': 'after'});
            late.complete('ran');
          } on Object catch (error) {
            late.complete(error);
          }
        }, timeout: timeout),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await hangs.future;
    limit.pass();
    await ended;
    external.complete();
    // The connection is back and the writes are gone.
    expect(await names(), isEmpty);
    // The body's query after the timeout did not run.
    expect(await late.future, isA<TransactionTimeoutException>());
    expect(await names(), isEmpty);
  });

  test('the connection serves the next transaction at once', () async {
    await expectLater(
      db.transaction(
        () => Completer<void>().future, // never completes
        timeout: timeout,
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await db.transaction(() async {
      await db.table('tt_items').insert({'name': 'next'});
    });
    expect(await names(), ['next']);
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a body within the timeout commits as usual', () async {
    var committed = false;
    final result = await db.transaction(() async {
      await db.table('tt_items').insert({'name': 'kept'});
      await db.afterCommit(() => committed = true);
      return 42;
    }, timeout: const Duration(seconds: 10));
    expect(result, 42);
    expect(committed, isTrue);
    expect(await names(), ['kept']);
  });

  test('after-commit callbacks of a timed-out body never run', () async {
    var ran = false;
    await expectLater(
      db.transaction(() async {
        await db.afterCommit(() => ran = true);
        await Future<void>.delayed(timeout * 3);
      }, timeout: timeout),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await Future<void>.delayed(timeout);
    expect(ran, isFalse);
  });

  test('a timed-out savepoint rolls back alone', () async {
    await db.transaction(() async {
      await db.table('tt_items').insert({'name': 'outer'});
      await expectLater(
        db.transaction(() async {
          await db.table('tt_items').insert({'name': 'inner'});
          await Future<void>.delayed(timeout * 3);
        }, timeout: timeout),
        throwsA(isA<TransactionTimeoutException>()),
      );
      await db.table('tt_items').insert({'name': 'outer again'});
    });
    expect(await names(), ['outer', 'outer again']);
  });

  test('a timeout is not retried', () async {
    var runs = 0;
    await expectLater(
      db.transaction(
        () async {
          runs++;
          await Future<void>.delayed(timeout * 3);
        },
        attempts: 3,
        timeout: timeout,
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    expect(runs, 1);
  });

  // Savepoints under a level that timed out (#154). Each body waits on a
  // Completer the test releases after the timeout, so nothing depends on
  // how long a sleep takes.

  test('a nested transaction after the timeout does not run', () async {
    final resume = Completer<void>();
    final nested = Completer<Object?>();
    await expectLater(
      db.transaction(() async {
        await resume.future;
        try {
          await db.transaction(
            () => db.table('tt_items').insert({'name': 'escaped'}),
          );
          nested.complete(null);
        } on Object catch (error) {
          nested.complete(error);
        }
      }, timeout: timeout),
      throwsA(isA<TransactionTimeoutException>()),
    );
    resume.complete();
    expect(await nested.future, isA<TransactionTimeoutException>());
    expect(await names(), isEmpty);
  });

  test('a savepoint open when its parent times out stops writing', () async {
    final childOpen = Completer<void>();
    final resume = Completer<void>();
    final after = Completer<Object?>();
    final call = Completer<Object?>();
    final limit = _HeldLimit(timeout);
    final ended = expectLater(
      limit.of(
        () => db.transaction(() async {
          try {
            await db.transaction(() async {
              await db.table('tt_items').insert({'name': 'inner-before'});
              childOpen.complete();
              await resume.future;
              try {
                await db.table('tt_items').insert({'name': 'inner-after'});
                after.complete(null);
              } on Object catch (error) {
                after.complete(error);
                rethrow;
              }
            });
            call.complete(null);
          } on Object catch (error) {
            call.complete(error);
          }
        }, timeout: timeout),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await childOpen.future;
    limit.pass();
    await ended;
    // Another transaction runs in between, on the same connection.
    await db.transaction(() => db.table('tt_items').insert({'name': 'other'}));
    resume.complete();
    expect(await after.future, isA<TransactionTimeoutException>());
    expect(await call.future, isA<TransactionTimeoutException>());
    expect(await names(), ['other']);
  });

  test('a timed-out savepoint cannot write into the transaction around '
      'it', () async {
    final resume = Completer<void>();
    final nested = Completer<Object?>();
    await db.transaction(() async {
      await db.table('tt_items').insert({'name': 'outer'});
      await expectLater(
        db.transaction(() async {
          await resume.future;
          try {
            await db.transaction(
              () => db.table('tt_items').insert({'name': 'escaped'}),
            );
            nested.complete(null);
          } on Object catch (error) {
            nested.complete(error);
          }
        }, timeout: timeout),
        throwsA(isA<TransactionTimeoutException>()),
      );
      resume.complete();
      expect(await nested.future, isA<TransactionTimeoutException>());
    });
    expect(await names(), ['outer']);
  });

  test('a query of a timed-out level fails without waiting for its open '
      'savepoint', () async {
    final childOpen = Completer<void>();
    final timedOut = Completer<void>();
    final resume = Completer<void>();
    final query = Completer<Object?>();
    final limit = _HeldLimit(timeout);
    final ended = expectLater(
      limit.of(
        () => db.transaction(() async {
          // Not awaited: the savepoint stays open while the level times out.
          final child = db.transaction(() async {
            childOpen.complete();
            await resume.future;
          });
          await childOpen.future;
          await timedOut.future;
          try {
            await db.table('tt_items').insert({'name': 'parent-after'});
            query.complete(null);
          } on Object catch (error) {
            query.complete(error);
          }
          await child.then((_) {}, onError: (_) {});
        }, timeout: timeout),
      ),
      throwsA(isA<TransactionTimeoutException>()),
    );
    await childOpen.future;
    limit.pass();
    await ended;
    timedOut.complete();
    // Answered while the savepoint's body is still waiting.
    expect(await query.future, isA<TransactionTimeoutException>());
    resume.complete();
    expect(await names(), isEmpty);
  });
  test('a body that was busy past the timeout does not commit', () async {
    // It never lets the timer run: a long loop, or SQLite at work.
    void work() {
      final watch = Stopwatch()..start();
      while (watch.elapsed < timeout * 2) {}
    }

    await db.connection();
    var committed = false;
    await expectLater(
      db.transaction(() async {
        await db.afterCommit(() => committed = true);
        await db.table('tt_items').insert({'name': 'late'});
        work();
      }, timeout: timeout),
      throwsA(isA<TransactionTimeoutException>()),
    );
    expect(committed, isFalse);
    expect(await names(), isEmpty);

    await db.transaction(() async {
      await db.table('tt_items').insert({'name': 'outer'});
      await expectLater(
        db.transaction(() async {
          await db.table('tt_items').insert({'name': 'inner'});
          work();
        }, timeout: timeout),
        throwsA(isA<TransactionTimeoutException>()),
      );
    });
    expect(await names(), ['outer']);
  });
}

/// Holds back the timer of a transaction's timeout until [pass]: what has to
/// happen before the time is up has happened then, however slow the machine.
final class _HeldLimit {
  _HeldLimit(this._limit);

  final Duration _limit;
  void Function()? _timeIsUp;

  /// What [body] gives, with its timers of the limit held back.
  T of<T>(T Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, after, run) {
        if (after != _limit) {
          return parent.createTimer(zone, after, run);
        }
        _timeIsUp = run;
        return parent.createTimer(zone, const Duration(days: 1), () {});
      },
    ),
  );

  void pass() => _timeIsUp!();
}
