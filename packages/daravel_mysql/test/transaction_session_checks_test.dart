// What a transaction sets for its session (foreign_key_checks and the like)
// ends with it: a ROLLBACK does not take a SET back, and after an error, a
// timeout or a cancel the body cannot do it either.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

DatabaseManager _manager() {
  final connection = ConnectionConfig.fromUrl('$_url?pool=1');
  return DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'mysql',
      connections: {'mysql': connection},
    ),
    drivers: const {
      'mysql': MySqlDriver.fromConfig,
      'mariadb': MySqlDriver.fromConfig,
    },
  );
}

void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  late DatabaseManager db;
  late DatabaseManager other;

  Future<void> drop() async {
    await db.statement('DROP TABLE IF EXISTS checks_child');
    await db.statement('DROP TABLE IF EXISTS checks_parent');
  }

  setUp(() async {
    if (skip != null) {
      return;
    }
    db = _manager();
    other = _manager();
    await drop();
    await db.statement(
      'CREATE TABLE checks_parent (id INT PRIMARY KEY, n INT NOT NULL) '
      'ENGINE=InnoDB',
    );
    await db.statement(
      'CREATE TABLE checks_child (id INT PRIMARY KEY, parent_id INT NOT NULL, '
      'CONSTRAINT checks_fk FOREIGN KEY (parent_id) '
      'REFERENCES checks_parent (id)) ENGINE=InnoDB',
    );
    await db.table('checks_parent').insert([
      for (var id = 1; id <= 60; id++) {'id': id, 'n': 0},
    ]);
    // Without it, a busy server may not know yet that there are rows. It then
    // reads and locks all of them for `id >= 10`, row 1 too.
    await db.statement('ANALYZE TABLE checks_parent');
  });
  tearDown(() async {
    if (skip == null) {
      await drop();
      await db.closeAll();
      await other.closeAll();
    }
  });

  Future<Object?> setting(String name) async =>
      (await db.select('SELECT @@SESSION.$name AS v')).single['v'];

  Future<Object?> session() async =>
      (await db.select('SELECT CONNECTION_ID() AS id')).single['id'];

  Future<void> off() => db.statement('SET FOREIGN_KEY_CHECKS = 0');

  Future<void> orphan(int id) =>
      db.table('checks_child').insert({'id': id, 'parent_id': 999});

  /// The next write on the pool, whose only connection the transaction had.
  Future<void> expectChecked() async {
    expect(await setting('foreign_key_checks'), 1);
    await expectLater(orphan(50), throwsA(isA<QueryException>()));
  }

  group('foreign key checks a transaction turned off are on again after', () {
    test('an error', () async {
      await expectLater(
        db.transaction(() async {
          await off();
          await orphan(1);
          await db.table('checks_child').insert({'id': 1, 'parent_id': 1});
        }),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await db.table('checks_child').count(), 0);
      await expectChecked();
    });

    test('a commit', () async {
      await db.transaction(() async {
        await off();
        await orphan(1);
      });
      expect(await db.table('checks_child').count(), 1);
      await expectChecked();
    });

    // CREATE commits, and the nested transaction opens the outer one again.
    for (final (how, fails) in [('a commit', false), ('an error', true)]) {
      for (final (order, first) in [('before', true), ('after', false)]) {
        test(
          '$how of a transaction opened again, turned off $order that',
          () async {
            await db.statement('DROP TABLE IF EXISTS checks_more');
            addTearDown(() => db.statement('DROP TABLE IF EXISTS checks_more'));
            final before = await session();
            final work = db.transaction(() async {
              if (first) {
                await off();
              }
              await db.statement('CREATE TABLE checks_more (n INT)');
              await db.transaction(() async {
                if (!first) {
                  await off();
                }
                await orphan(1);
              });
              if (fails) {
                throw StateError('broken');
              }
            });
            await (fails ? expectLater(work, throwsStateError) : work);
            expect(await db.table('checks_child').count(), fails ? 0 : 1);
            expect(await session(), isNot(before));
            await expectChecked();
          },
        );
      }
    }

    test('a deadlock, when the body still tries to turn them on', () async {
      final holding = Completer<void>();
      Object? refused;
      late Future<void> theirs;
      await expectLater(
        db.transaction(() async {
          await off();
          await db.table('checks_parent').where('id', 1).update({'n': 1});
          theirs = Zone.root.run(
            () => other.transaction(() async {
              await other.table('checks_parent').where('id', '>=', 10).update({
                'n': 7,
              });
              await other.table('checks_parent').where('id', 2).update({
                'n': 7,
              });
              holding.complete();
              await other.table('checks_parent').where('id', 1).update({
                'n': 7,
              });
            }),
          );
          await holding.future;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          try {
            await db.table('checks_parent').where('id', 2).update({'n': 1});
          } finally {
            try {
              await db.statement('SET FOREIGN_KEY_CHECKS = 1');
            } on Object catch (error) {
              refused = error;
            }
          }
        }),
        throwsA(isA<QueryException>()),
      );
      await theirs;
      expect(refused, isNotNull, reason: 'the transaction had ended');
      await expectChecked();
    });

    test('a timeout', () async {
      await expectLater(
        db.transaction(() async {
          await off();
          await Future<void>.delayed(const Duration(seconds: 1));
        }, timeout: const Duration(milliseconds: 200)),
        throwsA(isA<TransactionTimeoutException>()),
      );
      await expectChecked();
    });

    test('a cancel, while a statement runs or between two', () async {
      for (final wait in <Future<Object?> Function()>[
        () => db.select('SELECT SLEEP(2)'),
        () => Future<void>.delayed(const Duration(seconds: 1)),
      ]) {
        final token = CancellationToken();
        Timer(const Duration(milliseconds: 300), () => token.cancel('gone'));
        await expectLater(
          token.run(
            () => db.transaction(() async {
              await off();
              await wait();
            }),
          ),
          throwsA(isA<OperationCancelledException>()),
        );
        await expectChecked();
      }
    });

    test('a lost connection', () async {
      await expectLater(
        db.transaction(() async {
          await off();
          final id = await session();
          await Zone.root.run(() => other.statement('KILL CONNECTION $id'));
          await db.table('checks_parent').where('id', 1).update({'n': 1});
        }),
        throwsA(isA<QueryException>()),
      );
      await expectChecked();
    });

    test('a script inside it', () async {
      await db.transaction(
        () => db.unprepared(
          '/*!40014 SET @OLD=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0 */; '
          'INSERT INTO checks_child (id, parent_id) VALUES (1, 999)',
        ),
      );
      await expectChecked();
    });
  }, skip: skip);

  test('unique_checks and sql_mode too', () async {
    final mode = await setting('sql_mode');
    expect(await setting('unique_checks'), 1);
    await db.transaction(() async {
      await db.statement('SET SESSION unique_checks = OFF');
      await db.statement("SET @@SESSION.sql_mode = ''");
      expect(await setting('unique_checks'), 0);
      expect(await setting('sql_mode'), '');
    });
    expect(await setting('unique_checks'), 1);
    expect(await setting('sql_mode'), mode);
  }, skip: skip);

  test('a transaction that sets none of them keeps its connection', () async {
    final before = await session();
    await db.transaction(() async {
      await db.statement('SET @foreign = 1');
      await db.select('SELECT @@foreign_key_checks');
      await db.table('checks_parent').where('id', 1).update({'n': 1});
    });
    expect(await session(), before);
  }, skip: skip);

  test("MariaDB's SET STATEMENT is over with its statement", () async {
    final version = '${(await db.select('SELECT VERSION() AS v')).single['v']}';
    if (!version.contains('MariaDB')) {
      markTestSkipped('MySQL has no SET STATEMENT');
      return;
    }
    final before = await session();
    await db.transaction(
      () => db.statement(
        'SET STATEMENT foreign_key_checks = 0 FOR '
        'INSERT INTO checks_child (id, parent_id) VALUES (1, 999)',
      ),
    );
    expect(await session(), before);
    await expectChecked();
  }, skip: skip);

  test('outside a transaction a SET stays on its connection', () async {
    final before = await session();
    await off();
    expect(await setting('foreign_key_checks'), 0);
    expect(await session(), before);
  }, skip: skip);
}
