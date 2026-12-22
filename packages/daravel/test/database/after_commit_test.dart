import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `afterCommit` callbacks run once the outermost transaction commits, in
/// order, and never when the level that registered them rolled back: a
/// savepoint rolled back inside an outer transaction that goes on to
/// commit drops only its own.
void main() {
  late Directory dir;
  late DatabaseManager db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('after_commit_');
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
    await (await db.executor()).execute('CREATE TABLE items (name TEXT)');
  });

  tearDown(() async {
    await db.closeAll();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });

  Future<int> count() async =>
      (await db.select('SELECT COUNT(*) AS n FROM items')).first['n']! as int;

  test(
    'a baseline afterCommit callback can await a query on the wrapper',
    () async {
      await db.rollbackAfter(() async {
        var rows = 0;
        await db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('kept')");
          await db.afterCommit(() async {
            expect(db.transactionLevel(), 1);
            expect(db.inApplicationTransaction, isFalse);
            rows = await count().timeout(
              const Duration(seconds: 2),
              onTimeout: () => -1,
            );
          });
        });
        expect(rows, 1, reason: '-1 means the callback timed out');
      });
      expect(await count(), 0);
    },
  );

  test('late work under a baseline follows the application commit', () async {
    final events = <int>[];
    final outside = Completer<void>();
    late Future<void> afterWrapper;
    await db.rollbackAfter(() async {
      final resume = Completer<void>();
      late Future<void> later;
      await db.transaction(() async {
        await db.statement("INSERT INTO items VALUES ('temporary')");
        later = resume.future.then((_) async {
          expect(db.inTransactionOn(), isFalse);
          await db.afterCommit(() async {
            expect(db.inTransaction, isTrue);
            events.add(await count());
          });
        });
      });
      resume.complete();
      await later;
      expect(events, [1]);
      afterWrapper = outside.future.then((_) async {
        expect(db.inTransaction, isFalse);
        await db.afterCommit(() => events.add(-1));
      });
    });
    outside.complete();
    await afterWrapper;
    expect(events, [1]);
    expect(await count(), 0);
  }, timeout: const Timeout(Duration(seconds: 5)));

  test('a failing baseline callback leaves the wrapper usable', () async {
    final failure = StateError('push failed');
    final events = <String>[];
    await db.rollbackAfter(() async {
      await expectLater(
        db.transaction(() async {
          db.afterRollback(() => events.add('rollback'));
          await db.afterCommit(() => throw failure);
          await db.afterCommit(() => events.add('commit'));
        }),
        throwsA(same(failure)),
      );
      expect(events, ['commit']);
      expect(await count(), 0);
    });
  });

  test(
    'a late rollback hook runs immediately and the commit hook is discarded',
    () async {
      final resume = Completer<void>();
      late Future<void> later;
      final ran = <String>[];
      await expectLater(
        db.transaction(() async {
          later = resume.future.then((_) async {
            expect(db.inTransaction, isFalse);
            db.afterRollback(() => ran.add('undo'));
            await db.afterCommit(() => ran.add('push'));
          });
          throw StateError('abort');
        }),
        throwsStateError,
      );
      resume.complete();
      await later;
      expect(ran, ['undo']);
    },
  );

  test(
    'a late registration during commit does not mutate the running list',
    () async {
      final resume = Completer<void>();
      late Future<void> later;
      final ran = <String>[];
      await db.transaction(() async {
        later = resume.future.then((_) async {
          await db.afterCommit(() => ran.add('late'));
        });
        await db.afterCommit(() async {
          resume.complete();
          await later;
        });
        await db.afterCommit(() => ran.add('last'));
      });
      expect(ran, ['late', 'last']);
    },
  );

  test('late async callback errors reach a guarded awaiter', () async {
    final failure = StateError('push failed');
    final caught = Completer<Object>();
    final resume = Completer<void>();
    await db.transaction(() async {
      runZonedGuarded(() {
        unawaited(
          resume.future.then((_) async {
            try {
              await db.afterCommit(() async {
                await count();
                throw failure;
              });
            } catch (error) {
              caught.complete(error);
            }
          }),
        );
      }, (error, stack) => fail('uncaught: $error'));
    });
    resume.complete();
    expect(
      await caught.future.timeout(const Duration(seconds: 2)),
      same(failure),
    );
  });

  test('run after the outer commit, in order, once', () async {
    final ran = <String>[];
    await db.transaction(() async {
      await db.afterCommit(() => ran.add('outer-1'));
      await db.statement("INSERT INTO items VALUES ('a')");
      await db.transaction(() async {
        await db.afterCommit(() => ran.add('inner'));
        await db.statement("INSERT INTO items VALUES ('b')");
      });
      expect(ran, isEmpty, reason: 'a released savepoint is not a commit');
      await db.afterCommit(() => ran.add('outer-2'));
    });
    expect(ran, ['outer-1', 'inner', 'outer-2']);
    expect(await count(), 2);
  });

  test(
    'a rolled-back savepoint drops its callbacks, the outer keeps its own',
    () async {
      final ran = <String>[];
      await db.transaction(() async {
        await db.afterCommit(() => ran.add('outer'));
        await db.statement("INSERT INTO items VALUES ('kept')");
        try {
          await db.transaction(() async {
            await db.statement("INSERT INTO items VALUES ('dropped')");
            await db.afterCommit(() => ran.add('inner'));
            throw StateError('roll the savepoint back');
          });
        } on StateError {
          // The outer transaction goes on.
        }
        await db.afterCommit(() => ran.add('after'));
      });
      expect(ran, ['outer', 'after']);
      expect(await count(), 1);
    },
  );

  test('a rolled-back transaction runs nothing', () async {
    final ran = <String>[];
    await expectLater(
      db.transaction(() async {
        await db.statement("INSERT INTO items VALUES ('x')");
        await db.afterCommit(() => ran.add('never'));
        await db.transaction(() async {
          await db.afterCommit(() => ran.add('never either'));
        });
        throw StateError('abort');
      }),
      throwsStateError,
    );
    expect(ran, isEmpty);
    expect(await count(), 0);
  });

  test('outside a transaction the callback runs at once', () async {
    final ran = <String>[];
    await db.afterCommit(() => ran.add('now'));
    expect(ran, ['now']);
  });

  test(
    'a failing callback does not undo the commit; the rest still run',
    () async {
      final ran = <String>[];
      await expectLater(
        db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('committed')");
          await db.afterCommit(() => throw StateError('listener bug'));
          await db.afterCommit(() => ran.add('after the failure'));
        }),
        throwsStateError,
      );
      expect(await count(), 1, reason: 'the row was committed before');
      // Unlike Laravel (executeCallbacks stops at the first error): a job
      // pushed after commit must not be lost because an earlier callback
      // failed (G1.5, ACK 254).
      expect(ran, ['after the failure']);
    },
  );

  test('concurrent transactions keep their callbacks apart', () async {
    final ran = <String>[];
    Future<void> tx(String name, {required bool commit}) =>
        db.transaction(() async {
          await db.statement("INSERT INTO items VALUES ('$name')");
          await db.afterCommit(() => ran.add(name));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          if (!commit) {
            throw StateError(name);
          }
        });
    await Future.wait([
      tx('one', commit: true),
      tx('two', commit: false).catchError((Object _) {}),
      tx('three', commit: true),
    ]);
    expect(ran, unorderedEquals(['one', 'three']));
    expect(await count(), 2);
  });
}
