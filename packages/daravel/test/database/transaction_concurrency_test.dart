import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

void main() => forEachDatabase(transactionConcurrencyTests);

/// Concurrency inside `DB.transaction`: sibling savepoints started with
/// `Future.wait`, and queries that outlive their transaction (a missing
/// `await`). Also run on MySQL and MariaDB by
/// daravel_mysql/test/orm_matrix_test.dart.
void transactionConcurrencyTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, ['tx_items']);
    await schema.create('tx_items', (t) {
      t.id();
      t.string('name');
    });
  });
  tearDown(() => db.closeAll());

  Future<List<Object?>> names() async =>
      await db.table('tx_items').orderBy('id').pluck('name') as List<Object?>;

  Future<void> insert(String name) async {
    // A yield between statements, as real I/O interleaves them.
    await Future<void>.delayed(Duration.zero);
    await db.table('tx_items').insert({'name': name});
    await Future<void>.delayed(Duration.zero);
  }

  test('sibling savepoints in Future.wait keep each other\'s work', () async {
    await db.transaction(() async {
      final results = await Future.wait([
        db.transaction(() async {
          await insert('a1');
          await insert('a2');
          return 'a';
        }),
        db
            .transaction<String>(() async {
              await insert('b1');
              throw StateError('b fails');
            })
            .catchError((Object _) => 'b rolled back'),
      ]);
      expect(results, ['a', 'b rolled back']);
    });
    expect(await names(), ['a1', 'a2']);
  });

  test('50 parallel queries on one transaction connection', () async {
    // One connection carries the transaction; drivers queue its queries
    // (no interleaving on the wire), and a failure still rolls back all.
    await db.transaction(() async {
      await Future.wait([for (var i = 0; i < 25; i++) insert('p$i')]);
      final counts = await Future.wait([
        for (var i = 0; i < 25; i++) db.table('tx_items').count(),
      ]);
      expect(counts.toSet(), {25});
    });
    expect(await names(), hasLength(25));
    await expectLater(
      db.transaction(() async {
        await Future.wait([
          for (var i = 0; i < 25; i++) insert('q$i'),
          Future<void>.error(StateError('boom')),
        ]);
      }),
      throwsStateError,
    );
    // Give the remaining queued inserts a turn, then check nothing stayed.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(await names(), hasLength(25));
  });

  test('nested savepoints inside a sibling do not deadlock', () async {
    await db.transaction(() async {
      await Future.wait([
        db.transaction(() async {
          await insert('outer-a');
          await db.transaction(() => insert('inner-a'));
        }),
        db.transaction(() => insert('outer-b')),
      ]);
    });
    expect(await names(), unorderedEquals(['outer-a', 'inner-a', 'outer-b']));
  });

  test('a query that outlives its transaction fails loudly', () async {
    final late = Completer<Object?>();
    await db.transaction(() async {
      await insert('kept');
      // The missing `await`: runs after the transaction has finished.
      unawaited(
        Future<void>.delayed(
          const Duration(milliseconds: 20),
          () => db.table('tx_items').insert({'name': 'escaped'}),
        ).then((_) => late.complete(null), onError: late.complete),
      );
    });
    final error = await late.future;
    expect(
      error,
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('after its transaction finished'),
      ),
    );
    expect(await names(), ['kept']);
  });

  const limit = Duration(seconds: 5);
  final namesTheChild = isA<StateError>().having(
    (e) => e.message,
    'message',
    allOf(contains('daravel_sp_2'), contains('still open')),
  );

  // Issue #1023: the parent used to commit the writes of the open child and
  // drop its jobs.
  for (final timing in ['idle', 'in a query', 'not started']) {
    test('a body that returns over an open nested transaction ($timing) rolls '
        'everything back', () async {
      final events = <String>[];
      final ready = Completer<void>();
      final resume = Completer<void>();
      late Future<void> child;
      await expectLater(
        db
            .transaction(() async {
              await insert('parent');
              await db.afterCommit(() => events.add('parent committed'));
              db.afterRollback(() => events.add('parent undone'));
              child = db.transaction(() async {
                await insert('child');
                await db.afterCommit(() => events.add('child committed'));
                db.afterRollback(() => events.add('child undone'));
                if (timing == 'in a query') {
                  final query = insert('child again');
                  await Future<void>.delayed(Duration.zero);
                  ready.complete();
                  await query;
                } else {
                  ready.complete();
                }
                await resume.future;
              });
              // A handler now: it fails as soon as the parent has ended.
              child.ignore();
              if (timing != 'not started') {
                await ready.future;
              }
            })
            .timeout(limit),
        throwsA(namesTheChild),
      );
      expect(events, [
        if (timing != 'not started') 'child undone',
        'parent undone',
      ]);
      expect(await names(), isEmpty);
      resume.complete();
      await expectLater(child.timeout(limit), throwsA(namesTheChild));
      expect(await names(), isEmpty);

      // The connection is usable, and an awaited child still commits.
      await db.transaction(() async {
        await db.transaction(() => insert('next'));
        await db.afterCommit(() => events.add('next committed'));
      });
      expect(await names(), ['next']);
      expect(events.last, 'next committed');
    });
  }

  test('a savepoint that returns over an open one rolls back alone', () async {
    final events = <String>[];
    final ready = Completer<void>();
    final resume = Completer<void>();
    late Future<void> inner;
    await db.transaction(() async {
      await insert('kept');
      await db.afterCommit(() => events.add('outer committed'));
      await expectLater(
        db
            .transaction(() async {
              await insert('middle');
              inner = db.transaction(() async {
                await insert('inner');
                await db.afterCommit(() => events.add('inner committed'));
                db.afterRollback(() => events.add('inner undone'));
                ready.complete();
                await resume.future;
              });
              inner.ignore();
              await ready.future;
            })
            .timeout(limit),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('daravel_sp_3'),
          ),
        ),
      );
      expect(events, ['inner undone']);
      await insert('kept too');
    });
    resume.complete();
    await expectLater(inner.timeout(limit), throwsStateError);
    expect(events, ['inner undone', 'outer committed']);
    expect(await names(), ['kept', 'kept too']);
  });

  test('a caught error of Future.wait does not commit over the sibling '
      'still open', () async {
    final resume = Completer<void>();
    late Future<void> second;
    await expectLater(
      db
          .transaction(() async {
            final failed = db.transaction<void>(() async {
              await insert('failed');
              throw ArgumentError('first');
            });
            second = db.transaction(() async {
              await insert('open');
              await resume.future;
            });
            try {
              await Future.wait([failed, second], eagerError: true);
            } on ArgumentError {
              // The body goes on, and returns, without the second one.
            }
          })
          .timeout(limit),
      throwsA(namesTheChild),
    );
    resume.complete();
    await expectLater(second, throwsStateError);
    expect(await names(), isEmpty);
  });

  group("the framework's own savepoints, started by work the application "
      'cannot await', () {
    late CacheRepository cache;
    final failed = <Object>[];

    setUp(() async {
      failed.clear();
      final schema = await freshSchema(db, ['tx_cache', 'tx_cache_locks']);
      await schema.create('tx_cache', (t) {
        t.string('key').primary();
        t.mediumText('value');
        t.integer('expiration').index();
      });
      await schema.create('tx_cache_locks', (t) {
        t.string('key').primary();
        t.string('owner');
        t.integer('expiration').index();
      });
      cache = CacheRepository(
        DatabaseStore(
          db,
          table: 'tx_cache',
          lockTable: 'tx_cache_locks',
          pruneLottery: (0, 1),
        ),
        onRefreshError: (_, error, _) => failed.add(error),
      );
    });

    test('Cache.flexible refreshes outside the transaction, which '
        'commits', () async {
      const window = (Duration.zero, Duration(minutes: 5));
      // One turn later each time, to return at every point of the refresh.
      for (var turns = 0; turns < 40; turns++) {
        await db.table('tx_cache_locks').delete();
        await cache.flexible('k$turns', window, () => 'old');
        await db
            .transaction(() async {
              await insert('row $turns');
              expect(
                await cache.flexible(
                  'k$turns',
                  window,
                  // Of the refresh alone: the transaction must not wait for it
                  // or roll back over it.
                  () => db.transaction(() async {
                    await insert('refreshed $turns');
                    return 'new';
                  }),
                ),
                'old',
              );
              for (var i = 0; i < turns; i++) {
                await null;
              }
            })
            .timeout(limit);
      }
      const hour = (Duration(hours: 1), Duration(hours: 2));
      for (var turns = 0; turns < 40; turns++) {
        while (await cache.flexible('k$turns', hour, () => 'gone') != 'new') {
          expect(failed, isEmpty);
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
      expect(failed, isEmpty);
      expect(await names(), hasLength(80));
    });

    test('a miss of Cache.flexible inside one does not wait for who computes '
        'the value: that one may be waiting for its connection', () async {
      final shared = CacheRepository(MemoryStore());
      const window = (Duration(hours: 1), Duration(hours: 2));
      final computing = Completer<void>();
      final ended = Completer<void>();
      final outside = shared.flexible('k', window, () async {
        computing.complete();
        await ended.future; // Its turn comes after the transaction.
        return db.table('tx_items').count();
      });
      await computing.future;
      final inside = await db
          .transaction(() async {
            await insert('one');
            return shared.flexible(
              'k',
              window,
              () => db.table('tx_items').count(),
            );
          })
          .timeout(limit);
      expect(inside, 1);
      expect(await shared.flexible('k', window, () => 7), 1, reason: 'kept');
      ended.complete();
      expect(await outside, 1);
    });

    test('a cache write nobody awaits is committed too', () async {
      for (var turns = 0; turns < 30; turns++) {
        await db
            .transaction(() async {
              cache.add('a$turns', turns).ignore();
              for (var i = 0; i < turns; i++) {
                await null;
              }
            })
            .timeout(limit);
        expect(await cache.get<int>('a$turns'), turns);
      }
    });

    test('do not make it wait for a nested call left open', () async {
      final resume = Completer<void>();
      late Future<void> child;
      final watch = Stopwatch()..start();
      await expectLater(
        db
            .transaction(() async {
              final ready = Completer<void>();
              child = db.transaction(() async {
                await insert('child');
                ready.complete();
                await resume.future;
              });
              child.ignore();
              await ready.future;
              // Waits behind the child.
              cache.add('k', 1).ignore();
            })
            .timeout(limit),
        throwsA(namesTheChild),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      resume.complete();
      await expectLater(child, throwsStateError);
    });

    // A listener is the application's: what it leaves open counts, also when
    // the event is one of a savepoint the application did not ask for.
    for (final kind in ['transaction', 'query']) {
      test('a transaction that a $kind listener starts during one and does '
          'not await rolls the body back', () async {
        final events = <String>[];
        Future<void>? listened;
        void listener() {
          if (listened != null) {
            return;
          }
          listened = db.transaction(() async {
            await insert('listener');
            await db.afterCommit(() => events.add('listener committed'));
            await insert('listener again');
          })..ignore();
        }

        final remove = kind == 'transaction'
            ? db.listenTransactions((event) {
                if (event is DbTransactionCommitted && event.depth == 2) {
                  listener();
                }
              })
            : db.listen((event) {
                if (event.sql.toLowerCase().contains('count(')) {
                  listener();
                }
              });
        addTearDown(remove);
        await expectLater(
          db
              .transaction(() async {
                await insert('parent');
                if (kind == 'transaction') {
                  cache.add('k', 1).ignore();
                } else {
                  db.holdOpen(() => db.table('tx_items').count()).ignore();
                }
              })
              .timeout(limit),
          throwsA(namesTheChild),
        );
        await expectLater(listened, throwsStateError);
        expect(events, isEmpty);
        expect(await names(), isEmpty);
      });
    }

    test('a nested call made while the body has returned and waits for one '
        'rolls it back, and the error says when it was made', () async {
      final asked = Completer<void>();
      final answer = Completer<void>();
      late Future<void> late_;
      await expectLater(
        db
            .transaction(() async {
              db.holdOpen(() => answer.future).ignore();
              late_ = asked.future.then(
                (_) => db.transaction(() => insert('late')),
              )..ignore();
              // Once the body has returned.
              Timer(const Duration(milliseconds: 20), () {
                asked.complete();
                Timer.run(answer.complete);
              });
            })
            .timeout(limit),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('daravel_sp_2'),
              contains('after its body had returned'),
              isNot(contains('returned while')),
            ),
          ),
        ),
      );
      await expectLater(late_, throwsStateError);
      expect(await names(), isEmpty);
    });
  });
}
