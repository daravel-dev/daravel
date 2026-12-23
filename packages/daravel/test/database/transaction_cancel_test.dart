import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

void main() => forEachDatabase(transactionCancelTests);

/// `DB.transaction` in work whose [CancellationToken] is cancelled (a
/// request past its timeout, with `HTTP_CANCEL_ON_TIMEOUT=enforce`), with
/// nested transactions still open and with work that outlives it. Also run
/// on MySQL and MariaDB by daravel_mysql/test/orm_matrix_test.dart.
void transactionCancelTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, ['txc_items']);
    await schema.create('txc_items', (t) {
      t.id();
      t.string('name');
    });
  });
  tearDown(() => db.closeAll());

  const limit = Duration(seconds: 5);
  const reason = 'the request timed out';

  final timedOut = isA<OperationCancelledException>().having(
    (e) => e.reason,
    'reason',
    reason,
  );

  Future<List<Object?>> names() async =>
      await db.table('txc_items').orderBy('id').pluck('name') as List<Object?>;

  Future<void> insert(String name) =>
      db.table('txc_items').insert({'name': name});

  /// A token whose time runs out after [after]. With [late], its timer has
  /// not fired by then, as in an isolate that is busy.
  CancellationToken timeLimit(Duration after, {bool late = false}) {
    final token = CancellationToken()..expireIn(after, reason);
    if (!late) {
      final timer = Timer(after, () => token.cancel(reason));
      addTearDown(timer.cancel);
    }
    return token;
  }

  test('steps of CancellationToken.unbroken finish in a transaction opened '
      'inside it, and fail in one opened around it', () async {
    Future<void> steps(CancellationToken token, String name) async {
      await insert('$name, first');
      token.cancel(reason);
      await Future<void>.delayed(Duration.zero);
      await insert('$name, second');
    }

    final inside = CancellationToken();
    await inside.run(
      () => CancellationToken.unbroken(
        () => db.transaction(() => steps(inside, 'inside')),
      ),
    );
    expect(await names(), ['inside, first', 'inside, second']);

    final around = CancellationToken();
    late Future<void> late;
    await around.run(
      () => expectLater(
        db.transaction(
          () =>
              late = CancellationToken.unbroken(() => steps(around, 'around')),
        ),
        throwsA(timedOut),
      ),
    );
    await expectLater(late, throwsA(timedOut));
    expect(await names(), ['inside, first', 'inside, second']);
  });

  group('time that runs out while a nested transaction', () {
    for (final (state, returns, late) in [
      ('is open', false, false),
      ('waits its turn', false, false),
      ('is open, and the body returns', true, false),
      ('waits its turn, and the body returns', true, false),
      ('is open, and the body returns before the timer fires', true, true),
      (
        'waits its turn, and the body returns before the timer fires', //
        true, true,
      ),
    ]) {
      test('$state: one rollback, and the timeout is the error', () async {
        final waits = state.startsWith('waits');
        final undone = <String>[];
        final events = <TransactionEvent>[];
        final stray = <Object>[];
        db.listenTransactions(events.add);
        final hung = Completer<void>();
        // Settled in their own zone: an error does not leave runZonedGuarded.
        final outcomes = <Future<Object?>>[];
        Future<void> nested(Future<void> Function() body) {
          final call = db.transaction(body);
          outcomes.add(
            call.then<Object?>((_) => null, onError: (Object e) => e),
          );
          return call;
        }

        final resume = Completer<void>();
        const after = Duration(milliseconds: 100);
        final token = timeLimit(after, late: late);
        if (returns && !late) {
          token.onCancel(resume.complete);
        }

        late Object error;
        await runZonedGuarded(() async {
          try {
            await token
                .run(
                  () => db.transaction(() async {
                    await insert('parent');
                    db.afterRollback(() => undone.add('parent'));
                    await db.afterCommit(() => fail('it did not commit'));
                    final open = Completer<void>();
                    final first = nested(() async {
                      await insert('child');
                      db.afterRollback(() => undone.add('child'));
                      open.complete();
                      await hung.future;
                    });
                    await open.future;
                    final second = waits
                        ? nested(() => insert('second'))
                        : Future<void>.value();
                    if (late) {
                      await CancellationToken.uncancellable(
                        () => Future<void>.delayed(after * 2),
                      );
                    } else {
                      await (returns
                          ? resume.future
                          : Future.wait([first, second]));
                    }
                  }),
                )
                .timeout(limit);
            error = 'it committed';
          } on Object catch (thrown) {
            error = thrown;
          }
        }, (error, _) => stray.add(error));

        expect(error, timedOut);
        expect(
          [
            for (final event in events)
              if (event is! DbTransactionBeginning && event.depth == 1) event,
          ],
          [
            isA<DbTransactionRolledBack>().having(
              (e) => e.error,
              'error',
              timedOut,
            ),
          ],
        );
        expect(undone, ['child', 'parent']);
        // The one that waits fails now, not when the hanging one ends.
        if (waits) {
          expect(await outcomes.last.timeout(limit), timedOut);
        }
        hung.complete();
        expect(await outcomes.first.timeout(limit), timedOut);
        expect(stray, isEmpty);
        expect(token.listenerCount, 0);
        expect(await names(), isEmpty);

        // The connection serves the next transaction, nested ones too.
        await db.transaction(() => db.transaction(() => insert('next')));
        expect(await names(), ['next']);
      });
    }

    test('of a savepoint ends that savepoint alone, for work around it that '
        'has time', () async {
      final hung = Completer<void>();
      late Future<void> inner;
      await db.transaction(() async {
        await insert('outer');
        final token = CancellationToken();
        await expectLater(
          token
              .run(
                () => db.transaction(() async {
                  await insert('middle');
                  final open = Completer<void>();
                  inner = db.transaction(() async {
                    await insert('inner');
                    open.complete();
                    await hung.future;
                  })..ignore();
                  await open.future;
                  token.cancel(reason);
                }),
              )
              .timeout(limit),
          throwsA(timedOut),
        );
        await insert('outer again');
      });
      hung.complete();
      await expectLater(inner.timeout(limit), throwsA(timedOut));
      expect(await names(), ['outer', 'outer again']);
    });
  });

  group('late work of cancelled work', () {
    test('runs its after-commit callback: the commit happened', () async {
      final token = CancellationToken();
      final resume = Completer<void>();
      late Future<void> late;
      await token.run(
        () => db.transaction(() async {
          await insert('row');
          late = resume.future.then(
            (_) => db.afterCommit(() async {
              await insert('late callback');
              await db.transaction(() => insert('its transaction'));
            }),
          );
        }),
      );
      token.cancel(reason);
      resume.complete();
      await late.timeout(limit);
      expect(await names(), ['row', 'late callback', 'its transaction']);
    });

    test('runs its rollback callback', () async {
      final token = CancellationToken();
      final resume = Completer<void>();
      final undone = Completer<void>();
      await expectLater(
        token.run(
          () => db.transaction(() async {
            await insert('row');
            unawaited(
              resume.future.then(
                (_) => db.afterRollback(() async {
                  await insert('late undo');
                  undone.complete();
                }),
              ),
            );
            token.cancel(reason);
          }),
        ),
        throwsA(timedOut),
      );
      resume.complete();
      await undone.future.timeout(limit);
      expect(await names(), ['late undo']);
    });
  });

  group('with cache and locks in the database', () {
    late CacheRepository cache;
    final failed = <Object>[];

    setUp(() async {
      failed.clear();
      final schema = await freshSchema(db, ['txc_cache', 'txc_cache_locks']);
      await schema.create('txc_cache', (t) {
        t.string('key').primary();
        t.mediumText('value');
        t.integer('expiration').index();
      });
      await schema.create('txc_cache_locks', (t) {
        t.string('key').primary();
        t.string('owner');
        t.integer('expiration').index();
      });
      cache = CacheRepository(
        DatabaseStore(
          db,
          table: 'txc_cache',
          lockTable: 'txc_cache_locks',
          pruneLottery: (0, 1),
        ),
        onRefreshError: (_, error, _) => failed.add(error),
      );
    });

    test('a lock taken before the transaction is given back by its '
        'rollback', () async {
      final token = CancellationToken();
      final lock = cache.lock('one', ttl: const Duration(hours: 1));
      await expectLater(
        token.run(() async {
          expect(await lock.acquire(), isTrue);
          await db.transaction(() async {
            db.afterRollback(lock.release);
            token.cancel(reason);
          });
        }),
        throwsA(timedOut),
      );
      expect(await db.table('txc_cache_locks').count(), 0);
    });

    // The caller got the old value and is given up; the refresh is for the
    // callers after it.
    for (final commits in [true, false]) {
      test(
        'Cache.flexible refreshes for the others when the transaction of '
        'its cancelled caller ${commits ? 'has committed' : 'rolls back'}',
        () async {
          const window = (Duration.zero, Duration(minutes: 5));
          await cache.flexible('k', window, () => 'old');
          final token = CancellationToken();
          final computing = Completer<void>();
          final go = Completer<void>();
          final caller = token.run(
            () => db.transaction(() async {
              expect(
                await cache.flexible('k', window, () async {
                  computing.complete();
                  await go.future;
                  await db.transaction(() => insert('refreshed'));
                  return 'new';
                }),
                'old',
              );
              if (!commits) {
                token.cancel(reason);
              }
            }),
          );
          if (commits) {
            await caller;
            token.cancel(reason);
          } else {
            await expectLater(caller, throwsA(timedOut));
          }
          // Not before: SQLite has one connection, which the caller held.
          await computing.future.timeout(limit);
          go.complete();
          const hour = (Duration(hours: 1), Duration(hours: 2));
          final watch = Stopwatch()..start();
          while (await cache.flexible('k', hour, () => 'gone') != 'new') {
            expect(failed, isEmpty);
            expect(watch.elapsed, lessThan(limit));
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          while (await db.table('txc_cache_locks').count() != 0) {
            expect(watch.elapsed, lessThan(limit));
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(failed, isEmpty);
          expect(await names(), ['refreshed']);
        },
      );
    }
  });
}
