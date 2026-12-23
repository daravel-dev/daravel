import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// When the callbacks of a savepoint run (`afterRollback` when it rolls
/// back, `afterCommit` when it "commits" inside [DatabaseManager.rollbackAfter]):
/// before the next savepoint of the same level starts, and without waiting
/// for it.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('savepoint_callbacks_');
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, 'main.sqlite'),
          ),
        },
      ),
    );
    await db.statement('CREATE TABLE items (name TEXT)');
  });

  tearDown(() async {
    await db.closeAll().timeout(const Duration(seconds: 1), onTimeout: () {});
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<void> add(String name) =>
      db.statement('INSERT INTO items VALUES (?)', [name]);
  Future<List<Object?>> items() async => [
    for (final row in await db.select('SELECT name FROM items ORDER BY rowid'))
      row['name'],
  ];
  Future<void> pause() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  /// A wait that never ends is a failure, not a test run that stands still.
  Future<void> limited(Future<void> Function() body) =>
      body().timeout(const Duration(seconds: 4));

  // Each level that can have such callbacks: a savepoint that rolls back in
  // a transaction, and one that commits in a refreshDatabase test.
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
      /// A savepoint whose callback is [callback].
      Future<void> first(FutureOr<void> Function() callback) async {
        try {
          await db.transaction(() async {
            await register(callback);
            end();
          });
        } on _Undo {
          // As the caller expects.
        }
      }

      test('it has ended before the next savepoint starts', () async {
        final events = <String>[];
        await limited(
          () => outer(
            () => Future.wait([
              first(() async {
                events.add('callback');
                await pause();
                events.add('callback ended');
              }),
              db.transaction(() async => events.add('sibling')),
            ]),
          ),
        );
        expect(events, ['callback', 'callback ended', 'sibling']);
      });

      test('its queries and transactions do not wait for a savepoint that '
          'waits for it', () async {
        late List<Object?> seen;
        await limited(
          () => outer(() async {
            final a = first(() async {
              await add('query');
              await db.transaction(() async {
                await add('transaction');
                await db.transaction(() => add('nested'));
              });
              await Future.wait([
                db.transaction(() => add('together 1')),
                db.transaction(() => add('together 2')),
                add('together 3'),
              ]);
            });
            final b = db.transaction(() async {
              await a;
              await add('sibling');
            });
            await Future.wait([a, b]);
            seen = await items();
          }),
        );
        expect(seen.first, 'query');
        expect(seen.last, 'sibling');
        expect(seen, hasLength(7));
      });

      test('a transaction it does not wait for ends before the next '
          'savepoint starts', () async {
        final events = <String>[];
        await limited(
          () => outer(
            () => Future.wait([
              first(() {
                unawaited(
                  db.transaction(() async {
                    events.add('open');
                    await pause();
                    await add('left behind');
                    events.add('ended');
                  }),
                );
              }),
              db.transaction(() async => events.add('sibling')),
            ]),
          ),
        );
        expect(events, ['open', 'ended', 'sibling']);
      });

      test('nobody waits for a transaction it does not wait for', () async {
        await limited(
          () => outer(() async {
            final gate = Completer<void>();
            late Future<void> left;
            await first(() {
              left = db.transaction(() async {
                await gate.future;
                await add('left behind');
              });
            });
            gate.complete();
            await left;
            expect(await items(), ['left behind']);
          }),
        );
      });

      test(
        'a query it does not wait for is no part of the next savepoint',
        () async {
          await limited(
            () => outer(() async {
              await Future.wait([
                first(() => unawaited(add('left behind'))),
                db
                    .transaction<void>(() async {
                      await add('sibling');
                      throw const _Undo();
                    })
                    .onError<_Undo>((_, _) {}),
              ]);
              expect(await items(), ['left behind']);
            }),
          );
        },
      );

      test('work it leaves behind waits for later savepoints as any other '
          'query', () async {
        final late = Completer<void>();
        late Future<void> left;
        await limited(
          () => outer(() async {
            await first(() {
              left = late.future.then((_) => add('left behind'));
            });
            await expectLater(
              db.transaction(() async {
                late.complete();
                await pause();
                throw const _Undo();
              }),
              throwsA(isA<_Undo>()),
            );
            await left;
            // Written after the savepoint, not undone with it.
            expect(await items(), ['left behind']);
          }),
        );
      });

      test('work that a callback of a callback began still belongs to the '
          'outer one', () async {
        late List<Object?> seen;
        await limited(
          () => outer(() async {
            final a = first(() async {
              final go = Completer<void>();
              late Future<void> begun;
              await first(() {
                begun = go.future.then((_) => add('begun inside'));
              });
              go.complete();
              await begun;
            });
            final b = db.transaction(() async {
              await a;
              await add('sibling');
            });
            await Future.wait([a, b]);
            seen = await items();
          }),
        );
        expect(seen, ['begun inside', 'sibling']);
      });
    });
  }

  test('afterRollback: the same in a deeper level', () async {
    late List<Object?> seen;
    await limited(
      () => db.transaction(() async {
        await db.transaction(() async {
          final a = db
              .transaction<void>(() async {
                db.afterRollback(() async {
                  await add('query');
                  await db.transaction(() => add('transaction'));
                });
                throw const _Undo();
              })
              .onError<_Undo>((_, _) {});
          final b = db.transaction(() async {
            await a;
            await add('sibling');
          });
          await Future.wait([a, b]);
        });
        seen = await items();
      }),
    );
    expect(seen, ['query', 'transaction', 'sibling']);
  });

  // With `file` the callback gives the lock back; with `database` the lock is
  // undone with the savepoint, and the callback's own query must not hang.
  for (final store in ['file', 'database']) {
    test('a unique job that a rolled back savepoint gave up is dispatched by '
        'the next one ($store locks)', () async {
      final app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': p.join(dir.path, 'app.sqlite'),
            'CACHE_STORE': 'database',
            'CACHE_PATH': p.join(dir.path, 'cache'),
            'QUEUE_UNIQUE_LOCK_STORE': store,
            'QUEUE_CONNECTION': 'database',
            'QUEUE_AFTER_COMMIT': 'true',
          })
          .withLogLevel(LogLevel.emergency)
          .withMigrations(const [CreateCacheTable(), CreateJobsTable()])
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        await App.make<Migrator>().run();
        final queue = App.make<QueueManager>();
        Future<void> dispatch() => queue.push(_Report());
        await limited(
          () => DB.transaction(
            () => Future.wait([
              DB
                  .transaction<void>(() async {
                    DB.afterRollback(pause);
                    await dispatch();
                    throw const _Undo();
                  })
                  .onError<_Undo>((_, _) {}),
              DB.transaction(dispatch),
            ]),
          ),
        );
        expect(await DB.table('jobs').count(), 1);
      });
    });
  }
}

final class _Undo implements Exception {
  const _Undo();
}

final class _Report extends Job {
  @override
  String get jobName => 'Report';
  @override
  String? get uniqueId => 'monthly';
  @override
  Duration get uniqueFor => const Duration(minutes: 5);
  @override
  Map<String, Object?> toJson() => {};
  @override
  Future<void> handle(JobContext ctx) async {}
}
