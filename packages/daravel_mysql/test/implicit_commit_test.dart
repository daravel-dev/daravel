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
      for (final table in ['ic_rows', 'ic_more', 'migrations']) {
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

      test('that fails later takes back what came since the table', () async {
        await expectLater(
          migrate(() async {
            await create('ic_rows');
            await db.transaction(() => add(1));
            await add(2);
            throw StateError('broken');
          }),
          broken,
        );
        expect(await rows(), isEmpty);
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

      // The whole transaction with `innodb_rollback_on_timeout`, which only
      // the start of the server sets; the statement alone without it.
      test('a wait for a lock that rolled it back', () async {
        await create('ic_rows');
        await create('ic_more');
        await add(1);
        final whole = (await db.select(
          'SELECT @@innodb_rollback_on_timeout AS it',
        )).single['it'];
        final other = connect();
        await other.transaction(() async {
          await other.table('ic_rows').where('n', 1).update({'n': 1});
          await other.select('SELECT * FROM ic_rows FOR UPDATE');
          final work = db.transaction(() async {
            await db.table('ic_more').insert({'n': 1});
            await db.statement('SET SESSION innodb_lock_wait_timeout = 1');
            await expectLater(
              db.table('ic_rows').where('n', 1).update({'n': 2}),
              throwsA(isA<QueryException>()),
            );
            await db.select('SELECT 1');
            await db.transaction(() => db.table('ic_more').insert({'n': 2}));
          });
          await ('$whole' == '1' ? expectLater(work, gone) : work);
        });
        final left = await db.table('ic_more').count();
        // Never the second row alone and no error.
        expect(left, '$whole' == '1' ? 1 : 2);
      });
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
