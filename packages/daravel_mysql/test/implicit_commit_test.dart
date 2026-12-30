@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// MySQL and MariaDB commit at each `CREATE`, `ALTER` and `DROP`, also inside
/// `DB.transaction`, and the savepoints are gone with the transaction. A
/// nested transaction after it is one all the same.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('after a statement that commits', skip: skip, () {
    late DatabaseManager db;

    DatabaseManager connect({List<String> initCommands = const []}) {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      final manager = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'mysql',
          connections: {
            'mysql': ConnectionConfig(
              driver: 'mysql',
              database: uri.path.substring(1),
              host: uri.host,
              port: uri.hasPort ? uri.port : 3306,
              username: user.first,
              password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
              options: {'pool': 1, 'init_commands': initCommands},
            ),
          },
        ),
        drivers: const {'mysql': MySqlDriver.fromConfig},
      );
      addTearDown(manager.closeAll);
      return manager;
    }

    Future<void> clean() async {
      final schema = SchemaBuilder(await connect().executor());
      for (final table in ['ic_rows', 'ic_more', 'ic_new', 'migrations']) {
        await schema.dropIfExists(table);
      }
    }

    setUp(() async {
      await clean();
      db = connect();
    });
    tearDown(clean);

    Future<void> create(String table) async =>
        SchemaBuilder(await db.executor())
            .create(table, (t) => t.integer('n').unique());
    Future<void> add(int n) => db.table('ic_rows').insert({'n': n});
    Future<List<Object?>> rows() async => [
      for (final row in await db.table('ic_rows').orderBy('n').get()) row['n'],
    ];
    Future<List<String>> migrate(Future<void> Function() up) =>
        Migrator(db, [_Do('create_ic_rows', up)]).run();
    final broken = throwsA(
      isA<StateError>().having((e) => e.message, 'message', 'broken'),
    );

    group('a migration', () {
      test('creates a table and fills it in a transaction', () async {
        final after = <List<Object?>>[];
        expect(
          await migrate(() async {
            await create('ic_rows');
            await db.transaction(() async {
              await add(1);
              await db.transaction(() => add(2));
              await db.afterCommit(() async => after.add(await rows()));
            });
            await add(3);
            await db.transaction(() => add(4));
          }),
          ['create_ic_rows'],
        );
        expect(await rows(), [1, 2, 3, 4]);
        expect(after, [
          [1, 2, 3, 4],
        ], reason: 'once, when all of it is committed');
        expect(await db.table('migrations').count(), 1);
        expect(await migrate(() => fail('it ran')), isEmpty);
      });

      test('with a COMMIT of its own goes on, and is recorded', () async {
        // What `mysqldump` and phpMyAdmin write.
        const dump =
            'START TRANSACTION; CREATE TABLE ic_rows (n INT); '
            'INSERT INTO ic_rows VALUES (1); COMMIT;';
        for (final up in <Future<void> Function()>[
          () => db.unprepared(dump),
          () async {
            await create('ic_rows');
            await db.statement('COMMIT');
            await add(1);
          },
          () async {
            await create('ic_rows');
            await add(2);
            await db.unprepared('TRUNCATE ic_rows; ROLLBACK');
            await add(1);
          },
        ]) {
          expect(await migrate(up), ['create_ic_rows']);
          expect(await rows(), [1]);
          expect(await db.table('migrations').count(), 1);
          await clean();
        }
      });

      test('that reads a union after the table', () async {
        await migrate(() async {
          await create('ic_rows');
          await db
              .table('ic_rows')
              .select(['n'])
              .union(db.table('ic_rows').select(['n']))
              .get();
          await db.transaction(() => add(1));
        });
        expect(await rows(), [1]);
      });

      test('that fails later takes back what came since the first nested '
          'transaction after the table', () async {
        await expectLater(
          migrate(() async {
            await create('ic_rows');
            await add(7);
            await db.transaction(() => add(1));
            await add(2);
            throw StateError('broken');
          }),
          broken,
        );
        expect(await rows(), [7]);
        expect(await db.table('migrations').count(), 0);
      });

      test('creates tables in a transaction of its own', () async {
        await migrate(() async {
          await db.transaction(() async {
            await create('ic_rows');
            await add(1);
            await db.transaction(() async {
              await create('ic_more');
              await add(2);
            });
            await db.transaction(() => add(3));
          });
          await add(4);
        });
        expect(await rows(), [1, 2, 3, 4]);
        expect(await db.table('migrations').count(), 1);
      });

      test('of data only is whole or not there', () async {
        await create('ic_rows');
        await expectLater(
          migrate(() async {
            await add(1);
            await db.transaction(() => add(2));
            throw StateError('broken');
          }),
          broken,
        );
        expect(await rows(), isEmpty);
      });
    });

    test('a nested transaction rolls back alone', () async {
      await db.transaction(() async {
        await create('ic_rows');
        await add(1);
        await expectLater(
          db.transaction(() async {
            await add(2);
            throw StateError('broken');
          }),
          broken,
        );
        await expectLater(
          db.transaction(() => add(1)),
          throwsA(isA<QueryException>()),
          reason: 'a duplicate, as firstOrCreate meets it',
        );
        await add(3);
      });
      expect(await rows(), [1, 3]);
    });

    test('a nested transaction that committed so cannot roll back: the ones '
        'around it end', () async {
      await expectLater(
        db.transaction(() async {
          await expectLater(
            db.transaction(() async {
              await create('ic_rows');
              await add(1);
              await db.transaction(() => add(2));
              throw StateError('broken');
            }),
            broken,
          );
          await add(3);
        }),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('can no longer be used'),
          ),
        ),
      );
      expect(await rows(), [1], reason: 'committed on its own, before it');
    });

    group('a transaction that ended at an error is not opened again:', () {
      final gone = throwsA(
        predicate<Object>((e) => '$e'.contains('daravel_sp_2'), 'savepoint'),
      );

      test('a table that is there already', () async {
        await create('ic_rows');
        await expectLater(
          db.transaction(() async {
            await expectLater(create('ic_rows'), throwsA(anything));
            await db.select('SELECT 1');
            await db.transaction(() => add(1));
          }),
          gone,
        );
      });

      test('one that a table had committed before', () async {
        await create('ic_more');
        await expectLater(
          db.transaction(() async {
            await db.transaction(() async {
              await create('ic_rows');
              await db.transaction(() => add(1));
              // Commits as well, and fails: the server may have rolled back
              // for all that the driver can tell.
              await expectLater(create('ic_more'), throwsA(anything));
            });
          }),
          gone,
        );
      });

      /// Whether 1205 rolls the whole transaction back. Only the start of the
      /// server sets `innodb_rollback_on_timeout`, and the servers of CI do
      /// not: there these tests check that a transaction which is still open
      /// goes on, and 'a table that is there already' above, whose error
      /// comes after the commit, what follows one that has ended. Run them
      /// with the other answer against a server started with
      /// `--innodb-rollback-on-timeout=ON`.
      Future<bool> whole() async =>
          '${(await db.select('SELECT @@innodb_rollback_on_timeout AS it')).single['it']}' ==
          '1';

      /// Of such a server: the 1205 that ended it.
      final rolledBackWhole = throwsA(
        predicate<Object>(
          (e) => '$e'.contains('1205') && '$e'.contains('rolled back by'),
          'the lock wait timeout that ended it',
        ),
      );

      /// What is saved, as another connection sees it.
      Future<List<Object?>> saved() async => [
        for (final row in await connect().table('ic_more').orderBy('n').get())
          row['n'],
      ];

      /// Runs [work] while another connection has the row 1 of `ic_rows`.
      Future<void> withRowLocked(Future<void> Function() work) async {
        await create('ic_rows');
        await create('ic_more');
        await add(1);
        final other = connect();
        await other.transaction(() async {
          await other.select('SELECT * FROM ic_rows FOR UPDATE');
          await work();
        });
      }

      Future<void> more(int n) => db.table('ic_more').insert({'n': n});
      Future<void> waitInVain() async {
        await db.statement('SET SESSION innodb_lock_wait_timeout = 1');
        await expectLater(
          db.table('ic_rows').where('n', 1).update({'n': 2}),
          throwsA(isA<QueryException>()),
        );
      }

      test('a wait for a lock that rolled it back', () async {
        await withRowLocked(() async {
          final rolledBack = await whole();
          final work = db.transaction(() async {
            await more(1);
            await waitInVain();
            await db.select('SELECT 1');
            await db.transaction(() => more(2));
          });
          await (rolledBack ? expectLater(work, rolledBackWhole) : work);
          expect(await saved(), rolledBack ? isEmpty : [1, 2]);
        });
      });

      for (final (what, last) in <(String, Future<void> Function()?)>[
        ('nothing', null),
        ('a write', () => more(3)),
        ('a query', () => db.select('SELECT 1')),
        (
          'no autocommit',
          () async {
            await db.statement('SET autocommit = 0');
            await db.select('SELECT * FROM ic_more');
          },
        ),
      ]) {
        test('one whose savepoint a table had committed before, '
            '$what after the error', () async {
          await withRowLocked(() async {
            final rolledBack = await whole();
            final work = db.transaction(() async {
              await db.transaction(() async {
                await create('ic_new');
                await db.transaction(() => more(2));
                await waitInVain();
                await last?.call();
              });
            });
            // The driver cannot tell with autocommit off, and does not guess.
            await (rolledBack
                ? expectLater(work, rolledBackWhole)
                : what == 'no autocommit'
                ? expectLater(work, gone)
                : work);
          });
          expect(await saved(), switch (what) {
            _ when await whole() => isEmpty,
            'a write' => [2, 3],
            'no autocommit' => isEmpty,
            _ => [2],
          });
        });
      }

      test('a statement that failed and took back only itself', () async {
        await db.transaction(() async {
          await db.transaction(() async {
            await create('ic_rows');
            await db.transaction(() => add(1));
            await expectLater(add(1), throwsA(isA<QueryException>()));
          });
          await add(2);
        });
        expect(await rows(), [1, 2]);
      });
    });

    test('a duplicate row that the body catches ends nothing: a table and a '
        'nested transaction may come next', () async {
      await create('ic_rows');
      await db.transaction(() async {
        await add(1);
        await expectLater(add(1), throwsA(isA<QueryException>()));
        await create('ic_new');
        await db.transaction(() => add(2));
        await expectLater(
          db.transaction(() async {
            await add(3);
            throw StateError('broken');
          }),
          broken,
        );
        // The same within a nested one.
        await db.transaction(() async {
          await expectLater(
            db.statement('INSERT INTO ic_rows VALUES (1)'),
            throwsA(isA<QueryException>()),
          );
          await create('ic_more');
          await db.transaction(() async {});
        });
      });
      expect(await rows(), [1, 2]);
    });

    test('a duplicate row in a CREATE TABLE ... SELECT comes after its '
        'commit: whether a transaction is open is asked', () async {
      await create('ic_rows');
      await expectLater(
        db.transaction(() async {
          await db.transaction(() async {
            await create('ic_new');
            await db.transaction(() => add(1)); // Open again from here.
            await expectLater(
              db.statement(
                'CREATE TABLE ic_more (n INT UNIQUE) '
                'SELECT 1 AS n UNION ALL SELECT 1',
              ),
              throwsA(
                predicate<Object>((e) => '$e'.contains('1062'), 'error 1062'),
              ),
            );
          });
        }),
        throwsA(predicate<Object>((e) => '$e'.contains('1305'), 'error 1305')),
      );
    });

    group('locked tables', () {
      // START TRANSACTION would unlock them without a word.
      for (final lock in [
        'LOCK TABLES ic_rows WRITE',
        '/* mine */ lock table ic_rows write',
        '/*!40000 LOCK TABLES ic_rows WRITE */',
      ]) {
        test('are not unlocked by a nested transaction: $lock', () async {
          await create('ic_rows');
          await expectLater(
            db.transaction(() async {
              await db.statement(lock);
              await db.transaction(() => add(1));
            }),
            throwsA(
              predicate<Object>((e) => '$e'.contains('1305'), 'error 1305'),
            ),
          );
        });

        test('nor when a table was created before: $lock', () async {
          await expectLater(
            db.transaction(() async {
              await create('ic_rows');
              await db.statement(lock);
              await db.transaction(() => add(1));
            }),
            throwsA(
              predicate<Object>((e) => '$e'.contains('1305'), 'error 1305'),
            ),
          );
        });
      }

      test('that are unlocked again are none', () async {
        await db.transaction(() async {
          await create('ic_rows');
          await db.statement('LOCK TABLES ic_rows WRITE');
          await add(1);
          await db.statement('UNLOCK TABLES');
          await db.transaction(() => add(2));
        });
        expect(await rows(), [1, 2]);
      });
    });

    test('a ROLLBACK behind what commits by itself, or behind a temporary '
        'table, is an error', () async {
      await create('ic_rows');
      await expectLater(
        db.transaction(() async {
          await add(1);
          await db.unprepared('CREATE TABLE ic_more (n INT); ROLLBACK');
        }),
        throwsStateError,
      );
      expect(await rows(), [1], reason: 'the CREATE has saved it');
      for (final script in [true, false]) {
        await expectLater(
          db.transaction(() async {
            await add(2);
            const temporary = 'CREATE TEMPORARY TABLE ic_new (n INT)';
            if (script) {
              await db.unprepared('$temporary; ROLLBACK');
            } else {
              await db.statement(temporary);
              await db.statement('ROLLBACK');
            }
          }),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('with ROLLBACK as SQL'),
            ),
          ),
        );
        await db.statement('DROP TEMPORARY TABLE IF EXISTS ic_new');
        expect(await rows(), [1]);
      }
    });

    test('a ROLLBACK of the application is no such statement', () async {
      await create('ic_rows');
      await expectLater(
        db.transaction(() async {
          await db.transaction(() async {
            await add(1);
            await db.statement('ROLLBACK');
          });
        }),
        throwsA(
          predicate<Object>(
            (e) => '$e'.contains('ended by a COMMIT or ROLLBACK of its own'),
            'refused',
          ),
        ),
      );
      expect(await rows(), isEmpty);
    });

    test('text that names a savepoint is sent as it is', () async {
      final schema = SchemaBuilder(await db.executor());
      await schema.create('ic_more', (t) => t.text('body'));
      const texts = [
        'RELEASE SAVEPOINT daravel_sp_2',
        'ROLLBACK TO SAVEPOINT daravel_sp_2 failed',
        'SAVEPOINT daravel_sp_2',
      ];
      await db.transaction(() async {
        for (final text in texts) {
          await db.statement("INSERT INTO ic_more (body) VALUES ('$text')");
          await db.statement('INSERT INTO ic_more (body) VALUES (?)', [text]);
          await db.statement(
            'UPDATE ic_more SET body = body WHERE body = ? '
            '/* RELEASE SAVEPOINT daravel_sp_2 */',
            [text],
          );
        }
      });
      expect([
        for (final row in await db.table('ic_more').get()) row['body'],
      ], unorderedEquals([...texts, ...texts]));
    });

    test('a RELEASE of the application is answered by the server, also when '
        'it names the savepoint of a nested transaction', () async {
      Object? told;
      await db.transaction(() async {
        await db.transaction(() async {
          await create('ic_rows');
          try {
            await db.statement('RELEASE SAVEPOINT daravel_sp_2');
          } on QueryException catch (error) {
            told = error;
          }
          await add(1);
        });
      });
      expect('$told', contains('SAVEPOINT daravel_sp_2 does not exist'));
      expect(await rows(), [1]);
    });

    test('the connection goes back to its pool clean', () async {
      Future<Object?> id() async =>
          (await db.select('SELECT CONNECTION_ID() AS id')).single['id'];
      final before = await id();
      await db.transaction(() async {
        await create('ic_rows');
        await db.transaction(() => add(1));
      });
      expect(await id(), before);
      await connect().table('ic_rows').insert({'n': 2});
    });

    test('with autocommit off it is as before', () async {
      db = connect(initCommands: ['SET autocommit = 0']);
      await db.transaction(() async {
        await create('ic_rows');
        await db.transaction(() => add(1));
        await expectLater(
          db.transaction(() async {
            await add(2);
            throw StateError('broken');
          }),
          broken,
        );
      });
      db = connect();
      expect(await rows(), [1]);
    });
  });
}

/// Runs [work] as its `up`.
final class _Do extends Migration {
  const _Do(this.name, this.work);

  @override
  final String name;
  final Future<void> Function() work;

  @override
  Future<void> up(SchemaBuilder schema) => work();

  @override
  Future<void> down(SchemaBuilder schema) async {}
}
