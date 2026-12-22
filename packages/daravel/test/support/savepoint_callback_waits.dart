import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Undo implements Exception {
  const _Undo();
}

/// What the callbacks of a savepoint can wait for without a hang, on the
/// server behind [connect]; [table] is made and dropped.
void savepointCallbackWaits(
  DatabaseManager Function() connect, {
  String table = 'callback_waits',
}) {
  late DatabaseManager db;

  setUp(() async {
    db = connect();
    await db.statement('DROP TABLE IF EXISTS $table');
    await db.statement('CREATE TABLE $table (name VARCHAR(50))');
    final limit = DatabaseManager.callbackWaitLimit;
    addTearDown(() => DatabaseManager.callbackWaitLimit = limit);
  });

  tearDown(() async {
    // A transaction that hangs keeps its connection: a new manager drops.
    await db.closeAll().timeout(const Duration(seconds: 1), onTimeout: () {});
    final fresh = connect();
    await fresh
        .statement('DROP TABLE IF EXISTS $table')
        .timeout(const Duration(seconds: 2), onTimeout: () => 0);
    await fresh.closeAll();
  });

  void limit(int milliseconds) =>
      DatabaseManager.callbackWaitLimit = Duration(milliseconds: milliseconds);
  Future<void> add(String name) => db.table(table).insert({'name': name});
  Future<Set<Object?>> items() async => {
    for (final row in await db.table(table).get()) row['name'],
  };
  Future<void> pause([int milliseconds = 20]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  /// Shorter than the ten seconds a callback may hold up a savepoint: what
  /// ends in this time did not wait for them.
  Future<T> limited<T>(Future<T> Function() body) =>
      body().timeout(const Duration(seconds: 6));

  Matcher givenUp() => isA<StateError>().having(
    (e) => e.message,
    'message',
    contains('a callback of a savepoint started'),
  );

  for (final (name, outer, register, end) in [
    (
      'afterRollback',
      (Future<void> Function() body) => db.transaction(body),
      (FutureOr<void> Function() callback) async => db.afterRollback(callback),
      () => throw const _Undo(),
    ),
    (
      'afterCommit in rollbackAfter',
      (Future<void> Function() body) => db.rollbackAfter(body),
      (FutureOr<void> Function() callback) => db.afterCommit(callback),
      () {},
    ),
  ]) {
    group('$name:', () {
      /// A savepoint whose callback is [callback]; [body] runs in it first.
      Future<void> first(
        FutureOr<void> Function() callback, [
        Future<void> Function()? body,
      ]) async {
        try {
          await db.transaction(() async {
            await register(callback);
            await body?.call();
            end();
          });
        } on _Undo {
          // As the caller expects.
        }
      }

      Future<void> undone(Future<void> Function() body) async {
        try {
          await db.transaction(() async {
            await body();
            throw const _Undo();
          });
        } on _Undo {
          // As the caller expects.
        }
      }

      test('a transaction left behind can wait for a query that waited for '
          'the savepoint', () async {
        await limited(
          () => outer(() async {
            late Future<void> query;
            late Future<void> left;
            final a = first(() {
              left = db.transaction(() async {
                await query;
                await add('left behind');
              });
            }, pause);
            query = add('query');
            await Future.wait([a, query]);
            await left;
            expect(await items(), {'query', 'left behind'});
          }),
        );
      });

      test('a callback can wait for work of the body whose query waited for '
          'the savepoint', () async {
        await limited(
          () => outer(() async {
            late Future<void> work;
            final a = first(() async {
              await work;
              await add('callback');
            }, pause);
            work = Future(() async {
              await items();
              await add('work');
            });
            await Future.wait([a, work]);
            expect(await items(), {'work', 'callback'});
          }),
        );
      });

      test(
        'a callback can wait for a query that comes while it runs',
        () async {
          await limited(
            () => outer(() async {
              final runs = Completer<void>();
              final gate = Completer<void>();
              final a = first(() async {
                runs.complete();
                await gate.future;
              });
              await runs.future;
              await add('query');
              gate.complete();
              await a;
              expect(await items(), {'query'});
            }),
          );
        },
      );

      test('a query beside a callback is no part of a transaction of that '
          'callback', () async {
        await limited(
          () => outer(() async {
            final inside = Completer<void>();
            late Future<void> before;
            final a = first(() async {
              await undone(() async {
                await add('undone');
                inside.complete();
                await pause();
              });
              await undone(() => add('undone too'));
            }, pause);
            before = add('before');
            await inside.future;
            await Future.wait([a, before, add('during')]);
            expect(await items(), {'before', 'during'});
          }),
        );
      });

      for (final awaited in [false, true]) {
        test('a transaction ${awaited ? 'awaited' : 'left behind'} that waits '
            'for the next savepoint is rolled back with an error', () async {
          limit(300);
          await limited(
            () => outer(() async {
              late Future<void> b;
              late Future<void> refused;
              final a = first(() async {
                refused = expectLater(
                  db.transaction(() async {
                    await add('callback');
                    await b;
                    await add('never');
                  }),
                  throwsA(givenUp()),
                );
                if (awaited) {
                  await refused;
                }
              });
              b = db.transaction(() => add('next'));
              await Future.wait([a, b]);
              await refused;
              expect(await items(), {'next'});
            }),
          );
        });
      }

      test('a transaction left behind that waits for a later query is rolled '
          'back with an error', () async {
        limit(300);
        await limited(
          () => outer(() async {
            final query = Completer<void>();
            late Future<void> refused;
            await first(() {
              refused = expectLater(
                db.transaction(() => query.future),
                throwsA(givenUp()),
              );
            });
            await add('query');
            query.complete();
            await refused;
            expect(await items(), {'query'});
          }),
        );
      });

      test('the next savepoint starts when a callback waits for it', () async {
        limit(300);
        await limited(
          () => outer(() async {
            late Future<void> b;
            final a = first(() async {
              await add('before');
              await b;
              await db.transaction(() => add('after'));
              await add('last');
            });
            b = undone(() => add('undone'));
            await Future.wait([a, b, db.transaction(() => add('third'))]);
            expect(await items(), {'before', 'after', 'last', 'third'});
          }),
        );
      });

      test('the same in a callback of a callback, with a transaction behind '
          'it', () async {
        limit(300);
        await limited(
          () => outer(() async {
            final behind = Completer<void>();
            late Future<void> b;
            final a = first(() async {
              await Future.wait([
                first(() async {
                  await b;
                  await add('inner');
                }),
                db.transaction(() async {
                  await add('behind');
                  behind.complete();
                  await pause();
                }),
                add('query behind'),
              ]);
            });
            b = undone(() async {
              await add('undone');
              await pause();
            });
            await behind.future;
            await Future.wait([
              a,
              b,
              undone(() async {
                await add('undone too');
                await pause();
              }),
            ]);
            expect(await items(), {'inner', 'behind', 'query behind'});
          }),
        );
      });

      // The callback's second transaction waits behind the slow callbacks of
      // its first one, and leaves their queue when the limit has passed.
      test('a query that waits for a transaction that has to line up again '
          'is no part of one its callbacks open', () async {
        limit(200);
        await limited(
          () => outer(() async {
            final runs = Completer<void>();
            late Future<void> left;
            final a = first(() async {
              final both = Future.wait([
                first(() => pause(500)),
                first(() async {
                  left = undone(() async {
                    await add('undone');
                    await pause(400);
                  });
                  await pause(100);
                }),
              ]);
              runs.complete();
              await both;
            });
            await runs.future;
            await Future.wait([a, add('query')]);
            await left;
            expect(await items(), {'query'});
          }),
        );
      });

      test('nor does the next savepoint hang when it waits for that '
          'query', () async {
        limit(200);
        await limited(
          () => outer(() async {
            final runs = Completer<void>();
            final a = first(() async {
              final both = Future.wait([
                first(() => pause(500)),
                db.transaction(() => add('again')),
              ]);
              runs.complete();
              await both;
            });
            await runs.future;
            final query = add('query');
            await pause(); // It waits behind `again` by now.
            final b = db.transaction(() async {
              await query;
              await add('next');
            });
            await Future.wait([a, query, b]);
            expect(await items(), {'query', 'next', 'again'});
          }),
        );
      });

      // The callback has lost its turn when it needs the connection, and the
      // next savepoint waits for the end of the callback.
      for (final (what, late, written) in [
        (
          'a query',
          () async {
            await pause(500);
            await add('callback');
          },
          {'callback'},
        ),
        (
          'a transaction',
          () async {
            await pause(500);
            await db.transaction(() => add('callback'));
          },
          {'callback'},
        ),
        (
          'a transaction that has to line up again',
          () async {
            await Future.wait([
              first(() => pause(500)),
              db.transaction(() => add('callback')),
            ]);
          },
          {'callback'},
        ),
      ]) {
        test('the next savepoint is rolled back with an error when it waits '
            'for a callback that waits for it with $what', () async {
          limit(200);
          await limited(
            () => outer(() async {
              final a = first(late);
              final b = expectLater(
                db.transaction(() async {
                  await add('next');
                  await a;
                }),
                throwsA(
                  isA<StateError>().having(
                    (e) => e.message,
                    'message',
                    contains('a callback of an earlier one waited'),
                  ),
                ),
              );
              await Future.wait([a, b]);
              expect(await items(), written);
            }),
          );
        });
      }

      test('it is not when it still runs queries', () async {
        limit(200);
        await limited(
          () => outer(() async {
            final a = first(() async {
              await pause(300);
              await add('callback');
            });
            await Future.wait([
              a,
              db.transaction(() async {
                for (var i = 0; i < 8; i++) {
                  await add('import $i');
                  await pause(100);
                }
              }),
            ]);
            expect(await items(), hasLength(9));
          }),
        );
      });

      test('a transaction of a callback that still runs queries is not given '
          'up', () async {
        limit(300);
        await limited(
          () => outer(() async {
            final a = first(() {
              unawaited(
                db.transaction(() async {
                  for (var i = 0; i < 8; i++) {
                    await add('import $i');
                    await pause(100);
                  }
                }),
              );
            });
            await Future.wait([a, db.transaction(() => add('next'))]);
            expect(await items(), hasLength(9));
          }),
        );
      });

      test('nor one that is waited for in turns, by each for less than the '
          'limit', () async {
        limit(400);
        await limited(
          () => outer(() async {
            final short = Completer<void>();
            final long = Completer<void>();
            final a = first(() async {
              await db.transaction(() async {
                short.complete();
                await pause(50);
              });
              await db.transaction(() async {
                long.complete();
                await pause(500);
                await add('slow');
              });
            });
            await short.future;
            await add('first');
            await long.future;
            await pause(250);
            await add('second');
            await a;
            expect(await items(), {'first', 'slow', 'second'});
          }),
        );
      });

      test('nor one that nothing waits for', () async {
        limit(100);
        await limited(
          () => outer(() async {
            late Future<void> left;
            await first(() {
              left = db.transaction(() async {
                await pause(400);
                await add('left behind');
              });
            });
            await left;
            expect(await items(), {'left behind'});
          }),
        );
      });
    });
  }

  test('the end of the level around it ends every wait', () async {
    late Future<void> left;
    late Future<void> next;
    late Future<void> query;
    Matcher timedOut() => throwsA(isA<TransactionTimeoutException>());
    await limited(() async {
      await expectLater(
        db.transaction(() async {
          final a = db
              .transaction<void>(() async {
                db.afterRollback(() {
                  left = expectLater(
                    db.transaction(() async {
                      await add('left behind');
                      await next;
                      await add('never');
                    }),
                    timedOut(),
                  );
                });
                throw const _Undo();
              })
              .onError<_Undo>((_, _) {});
          next = expectLater(db.transaction(() => add('next')), timedOut());
          await a;
          query = expectLater(add('query'), timedOut());
          await Completer<void>().future;
        }, timeout: const Duration(milliseconds: 200)),
        timedOut(),
      );
      await Future.wait([left, next, query]);
      expect(await items(), isEmpty);
    });
  });
}
