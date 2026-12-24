// An error at which the server rolls back the whole transaction, not the
// statement: a deadlock (1213), and on MariaDB with
// innodb_snapshot_isolation (on by default since 11.6) the write or locking
// read of a row changed since the transaction's snapshot (1020). The
// connection is in autocommit then, so nothing the body does afterwards may
// reach the server.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`;
/// skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

DatabaseManager _manager() {
  final uri = Uri.parse(_url!);
  final user = uri.userInfo.split(':');
  return DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'mysql',
      connections: {
        'mysql': ConnectionConfig(
          driver: 'mysql',
          host: uri.host,
          port: uri.port,
          database: uri.pathSegments.first,
          username: Uri.decodeComponent(user.first),
          password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
          options: const {'pool': 1},
        ),
      },
    ),
    drivers: {'mysql': MySqlDriver.fromConfig},
  );
}

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  late DatabaseManager db;
  late DatabaseManager other;

  setUp(() async {
    if (skip != null) {
      return;
    }
    db = _manager();
    other = _manager();
    await db.statement('DROP TABLE IF EXISTS tx_ended');
    await db.statement(
      'CREATE TABLE tx_ended (id INT PRIMARY KEY, n INT NOT NULL) '
      'ENGINE=InnoDB',
    );
    await db.table('tx_ended').insert([
      for (var id = 1; id <= 60; id++) {'id': id, 'n': 0},
    ]);
    // Without it, a busy server may not know yet that there are rows. It then
    // reads and locks all of them for `id >= 10`, row 1 too.
    await db.statement('ANALYZE TABLE tx_ended');
  });
  tearDown(() async {
    if (skip == null) {
      await db.statement('DROP TABLE IF EXISTS tx_ended');
      await db.closeAll();
      await other.closeAll();
    }
  });

  Future<int> set(DatabaseManager db, int id, int n) =>
      db.table('tx_ended').where('id', id).update({'n': n});

  /// The rows another value than the test's setup was written to.
  Future<Map<Object?, Object?>> written() async => {
    for (final row
        in await db
            .table('tx_ended')
            .where('id', '<=', 9)
            .where('n', '!=', 0)
            .orderBy('id')
            .get())
      row['id']: row['n'],
  };

  /// Set by a test: starts a statement right behind the failing one.
  void Function()? behind;
  setUp(() => behind = null);

  /// Set by a test: a locking read of row 2 fails, not a write of it.
  var reads = false;
  setUp(() => reads = false);

  Future<Object?> failingUpdate() {
    final failing = reads
        ? db.table('tx_ended').where('id', 2).sharedLock().get()
        : set(db, 2, 1);
    behind?.call();
    return failing;
  }

  /// Sets row 2 in the current transaction of [db], which holds row 1, and
  /// fails with 1213: the other transaction has written more rows, so the
  /// server ends this one.
  Future<void> deadlock() async {
    final holding = Completer<void>();
    final theirs = Zone.root.run(
      () => other.transaction(() async {
        await other.table('tx_ended').where('id', '>=', 10).update({'n': 7});
        await other.table('tx_ended').where('id', 2).lockForUpdate().get();
        holding.complete();
        await other.table('tx_ended').where('id', 1).lockForUpdate().get();
      }),
    );
    await holding.future;
    // Until they wait for row 1. Should they come second, it is a deadlock
    // all the same.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    try {
      await failingUpdate();
    } finally {
      await theirs;
    }
  }

  /// The same with 1020: row 2 changes after this transaction's snapshot.
  Future<void> changed() async {
    await db.table('tx_ended').where('id', 3).first();
    await Zone.root.run(() => set(other, 2, 5));
    try {
      await failingUpdate();
    } finally {
      await Zone.root.run(() => set(other, 2, 0));
    }
  }

  Future<bool> snapshotIsolation() async =>
      (await db.select("SHOW VARIABLES LIKE 'innodb_snapshot_isolation'"))
          .any((row) => row.values.contains('ON'));

  Matcher failsWith(int code) => throwsA(
    predicate<Object>((error) {
      final cause = error is QueryException ? error.previous : error;
      return cause is MySQLServerException && cause.errorCode == code;
    }, 'a server error $code'),
  );

  for (final (code, what, failing) in [
    (1213, 'a deadlock', deadlock),
    (1020, 'a row changed since the snapshot', changed),
  ]) {
    group('$what ($code)', () {
      Future<bool> skipped() async {
        if (code == 1020 && !await snapshotIsolation()) {
          markTestSkipped('needs innodb_snapshot_isolation');
          return true;
        }
        return false;
      }

      test('that leaves the body is retried with attempts', () async {
        if (await skipped()) {
          return;
        }
        var attempts = 0;
        await db.transaction(() async {
          attempts++;
          await set(db, 1, 1);
          if (attempts == 1) {
            await failing();
          }
          await set(db, 4, 1);
        }, attempts: 2);
        expect(attempts, 2);
        expect(await written(), {1: 1, 4: 1});
      }, skip: skip);

      test('that leaves the body: the statements still waiting behind it do '
          'not reach the table', () async {
        if (await skipped()) {
          return;
        }
        final waited = <Future<Object?>>[];
        behind = () => waited.addAll([
          for (var i = 0; i < 40; i++)
            set(
              db,
              4,
              1,
            ).then<Object?>((_) => null, onError: (Object error) => error),
        ]);
        await expectLater(
          db.transaction(() async {
            await set(db, 1, 1);
            await failing();
          }),
          failsWith(code),
        );
        expect(await Future.wait(waited), everyElement(isNotNull));
        expect(await written(), isEmpty);
      }, skip: skip);

      test('that the body catches: what it writes after it does not reach '
          'the table, and the transaction fails', () async {
        if (await skipped()) {
          return;
        }
        final callbacks = <String>[];
        Object? later;
        await expectLater(
          db.transaction(() async {
            await set(db, 1, 1);
            await db.afterCommit(() => callbacks.add('commit before'));
            db.afterRollback(() => callbacks.add('rollback'));
            await expectLater(failing(), failsWith(code));
            await db.afterCommit(() => callbacks.add('commit after'));
            try {
              await set(db, 4, 1);
            } on Object catch (error) {
              later = error;
            }
          }),
          failsWith(code),
        );
        expect(await written(), isEmpty);
        expect('$later', contains('rolled back'));
        expect(callbacks, ['rollback']);
        // The connection, the only one of the pool, is as good as before.
        await db.transaction(() => set(db, 5, 1));
        expect(await written(), {5: 1});
      }, skip: skip);

      test('that the body catches, and nothing after it: the transaction '
          'fails, and is retried with attempts', () async {
        if (await skipped()) {
          return;
        }
        var attempts = 0;
        await db.transaction(() async {
          await set(db, 1, ++attempts);
          if (attempts == 1) {
            await expectLater(failing(), failsWith(code));
          }
        }, attempts: 2);
        expect(attempts, 2);
        expect(await written(), {1: 2});
      }, skip: skip);

      test(
        'a statement that waited behind it does not reach the table',
        () async {
          if (await skipped()) {
            return;
          }
          late Future<Object?> waited;
          behind = () => waited = set(
            db,
            4,
            1,
          ).then<Object?>((_) => null, onError: (Object error) => error);
          await expectLater(
            db.transaction(() async {
              await set(db, 1, 1);
              await expectLater(failing(), failsWith(code));
              expect(await waited, isNotNull);
            }),
            failsWith(code),
          );
          expect(await written(), isEmpty);
        },
        skip: skip,
      );

      test(
        'in a nested transaction whose error the outer one catches',
        () async {
          if (await skipped()) {
            return;
          }
          await expectLater(
            db.transaction(() async {
              await set(db, 1, 1);
              await expectLater(
                db.transaction(() async {
                  await set(db, 5, 1);
                  await failing();
                }),
                failsWith(code),
              );
              await set(db, 4, 1);
            }),
            throwsA(anything),
          );
          expect(await written(), isEmpty);
        },
        skip: skip,
      );

      test('in a nested transaction whose error the outer one catches: '
          'retried with attempts', () async {
        if (await skipped()) {
          return;
        }
        var attempts = 0;
        await db.transaction(() async {
          await set(db, 1, ++attempts);
          if (attempts == 1) {
            await expectLater(db.transaction(failing), failsWith(code));
          }
        }, attempts: 2);
        expect(attempts, 2);
        expect(await written(), {1: 2});
      }, skip: skip);

      test('in a nested transaction whose error the outer one catches and '
          'queries on: retried with attempts', () async {
        if (await skipped()) {
          return;
        }
        var attempts = 0;
        await db.transaction(() async {
          await set(db, 1, ++attempts);
          if (attempts == 1) {
            await expectLater(db.transaction(failing), failsWith(code));
          }
          await set(db, 4, 1);
        }, attempts: 2);
        expect(attempts, 2);
        expect(await written(), {1: 2, 4: 1});
      }, skip: skip);

      for (final (isRead, statement) in [
        (false, 'a write'),
        (true, 'a locking read'),
      ]) {
        test('of $statement in a nested transaction, that leaves both: the '
            'whole is run again, and only the second try is saved', () async {
          if (await skipped()) {
            return;
          }
          reads = isRead;
          var attempts = 0;
          final callbacks = <String>[];
          await db.transaction(() async {
            final attempt = ++attempts;
            await db.afterCommit(() => callbacks.add('commit $attempt'));
            db.afterRollback(() => callbacks.add('rollback $attempt'));
            await db.statement('UPDATE tx_ended SET n = n + 1 WHERE id = 1');
            await db.transaction(() async {
              await db.afterCommit(
                () => callbacks.add('nested commit $attempt'),
              );
              await db.statement('UPDATE tx_ended SET n = n + 1 WHERE id = 5');
              if (attempt == 1) {
                await failing();
              }
            });
          }, attempts: 2);
          expect(callbacks, ['rollback 1', 'commit 2', 'nested commit 2']);
          expect(await written(), {1: 1, 5: 1});
        }, skip: skip);
      }

      test('that a nested transaction catches itself', () async {
        if (await skipped()) {
          return;
        }
        await expectLater(
          db.transaction(() async {
            await set(db, 1, 1);
            await db.transaction(() async {
              await expectLater(failing(), failsWith(code));
              await set(db, 4, 1).then<void>((_) {}, onError: (_) {});
            });
          }),
          throwsA(anything),
        );
        expect(await written(), isEmpty);
      }, skip: skip);
    });
  }
}
