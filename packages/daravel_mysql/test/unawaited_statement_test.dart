@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/database_driver.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// A map that has no JSON.
final _noJson = {'n': double.nan};

/// A level whose body has returned.
final class _Level implements TransactionLevel {
  final List<Object> errors = [];
  @override
  bool get isLeftBehind => true;
  @override
  void failed(Object error, StackTrace stackTrace) => errors.add(error);
  @override
  bool get hasFailed => errors.isNotEmpty;
}

DatabaseManager managerOf(MySqlDriver db) => DatabaseManager(
  DatabaseConfig(
    defaultConnection: 'mysql',
    connections: {
      'mysql': const ConnectionConfig(driver: 'mysql', database: 'x'),
    },
  ),
  drivers: {'mysql': (_, _, {onWarning}) => db},
);

/// A transaction whose body returns with statements still running: success
/// has everything, failure has nothing.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('a statement the body of a transaction left behind', skip: skip, () {
    late MySqlDriver db;

    setUp(() async {
      final uri = Uri.parse(_url!);
      final user = uri.userInfo.split(':');
      db = MySqlDriver(
        host: uri.host,
        port: uri.hasPort ? uri.port : 3306,
        database: uri.path.replaceFirst('/', ''),
        username: user.first,
        password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
        maxConnections: 1,
      );
      await db.connect();
      addTearDown(db.close);
      await db.execute('DROP TABLE IF EXISTS unawaited_statement');
      await db.execute('CREATE TABLE unawaited_statement (id INT PRIMARY KEY)');
      addTearDown(() => db.execute('DROP TABLE unawaited_statement'));
    });

    Future<List<Object?>> rows() async => [
      for (final row in await db.select(
        'SELECT id FROM unawaited_statement ORDER BY id',
      ))
        row['id'],
    ];

    final duplicate = isA<MySQLServerException>().having(
      (e) => e.errorCode,
      'errorCode',
      1062,
    );
    final neverSent = isA<MySQLClientException>().having(
      (e) => e.message,
      'message',
      contains('never sent'),
    );

    /// Starts an INSERT of each of [values] without waiting; what fails goes
    /// to [failed].
    void insert(QueryExecutor tx, List<Object?> values, List<Object> failed) {
      for (final value in values) {
        unawaited(
          tx
              .execute('INSERT INTO unawaited_statement VALUES (?)', [value])
              .then<void>((_) {}, onError: failed.add),
        );
      }
    }

    test('is committed with the rest', () async {
      final failed = <Object>[];
      final result = await db.transaction((tx) async {
        insert(tx, [1, 7, 2], failed);
        return 'done';
      });
      expect(result, 'done');
      expect(failed, isEmpty);
      expect(await rows(), [1, 2, 7]);
    });

    test('and that the server refuses rolls back and throws; what waited '
        'behind it is not sent', () async {
      final failed = <Object>[];
      await expectLater(
        db.transaction((tx) async => insert(tx, [1, 1, 2], failed)),
        throwsA(duplicate),
      );
      expect(failed, [duplicate, neverSent]);
      expect(await rows(), isEmpty);
      // The connection is as good as before.
      await db.transaction((tx) async => insert(tx, [3], failed));
      expect(await rows(), [3]);
      expect(failed, hasLength(2));
    });

    // Such a value fails in the call when nothing runs before it.
    for (final prepared in [false, true]) {
      final when = prepared ? 'a kept statement' : 'a new statement';
      for (final (where, values) in [
        ('first', [Object(), 1, 2]),
        ('between', [1, Object(), 2]),
        ('last', [1, 2, Object()]),
        ('alone', [Object()]),
        // Fails before the statement reaches the connection.
        ('no JSON, first', [_noJson, 1, 2]),
        ('no JSON, between', [1, _noJson, 2]),
        ('no JSON, last', [1, 2, _noJson]),
        ('no JSON, alone', [_noJson]),
      ]) {
        test('and whose value cannot be sent does the same: $where, '
            '$when', () async {
          if (prepared) {
            await db.execute('INSERT INTO unawaited_statement VALUES (?)', [9]);
            await db.execute('DELETE FROM unawaited_statement');
          }
          final failed = <Object>[];
          await expectLater(
            db.transaction((tx) async => insert(tx, values, failed)),
            throwsA(isNot(neverSent)),
          );
          expect(failed.first, isNot(neverSent));
          expect(
            failed.skip(1),
            everyElement(neverSent),
            reason: 'what waited behind it',
          );
          expect(
            failed,
            hasLength(values.length - values.indexWhere((v) => v is! int)),
          );
          expect(await rows(), isEmpty);
        });
      }

      for (final bad in [Object(), _noJson]) {
        test(
          '${bad is Map ? 'JSON' : 'a value'} that cannot be sent whose error the body waits for and '
          'catches does not count: $when',
          () async {
            if (prepared) {
              await db.execute('INSERT INTO unawaited_statement VALUES (?)', [
                9,
              ]);
              await db.execute('DELETE FROM unawaited_statement');
            }
            final failed = <Object>[];
            Future<void> sendBad(QueryExecutor tx) => expectLater(
              tx.execute('INSERT INTO unawaited_statement VALUES (?)', [bad]),
              throwsA(isNot(neverSent)),
            );
            // First, with statements after it, and as the last thing of the body.
            await db.transaction((tx) async {
              await sendBad(tx);
              await tx.execute('INSERT INTO unawaited_statement VALUES (?)', [
                1,
              ]);
              await sendBad(tx);
              insert(tx, [2], failed);
            });
            await db.transaction((tx) async {
              insert(tx, [3], failed);
              await sendBad(tx);
            });
            await db.transaction((tx) async {
              try {
                await tx.execute('INSERT INTO unawaited_statement VALUES (?)', [
                  bad,
                ]);
              } on Object {
                return;
              }
            });
            expect(failed, isEmpty);
            expect(await rows(), [1, 2, 3]);
          },
        );
      }
    }

    test('and whose text holds a NUL does the same', () async {
      final failed = <Object>[];
      await expectLater(
        db.transaction((tx) async {
          insert(tx, [1], failed);
          unawaited(
            tx
                .execute("INSERT INTO unawaited_statement VALUES ('2\u0000')")
                .then<void>((_) {}, onError: failed.add),
          );
        }),
        throwsA(isA<NulInSqlException>()),
      );
      expect(failed, [isA<NulInSqlException>()]);
      expect(await rows(), isEmpty);
    });

    test('and whose work was given up before does the same', () async {
      final failed = <Object>[];
      final work = CancellationToken();
      await expectLater(
        work.run(
          () => db.transaction((tx) async {
            await tx.execute('INSERT INTO unawaited_statement VALUES (1)');
            work.cancel('the request timed out');
            insert(tx, [2], failed);
          }),
        ),
        throwsA(isA<OperationCancelledException>()),
      );
      expect(failed, [isA<OperationCancelledException>()]);
      expect(await rows(), isEmpty);
    });

    test('and whose value cannot be sent, of a SET, does the same', () async {
      final failed = <Object>[];
      await expectLater(
        db.transaction((tx) async {
          insert(tx, [1], failed);
          unawaited(
            tx
                .execute('SET @unawaited = ?', [_noJson])
                .then<void>((_) {}, onError: failed.add),
          );
        }),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      expect(failed, [isA<JsonUnsupportedObjectError>()]);
      expect(await rows(), isEmpty);
    });

    test('and that has no bindings does the same', () async {
      // Checked as one statement first, in one turn with it.
      final failed = <Object>[];
      await expectLater(
        db.transaction((tx) async {
          for (final id in [1, 1, 2]) {
            unawaited(
              tx
                  .execute('INSERT INTO unawaited_statement VALUES ($id)')
                  .then<void>((_) {}, onError: failed.add),
            );
          }
        }),
        throwsA(duplicate),
      );
      expect(failed, [duplicate, neverSent]);
      expect(await rows(), isEmpty);
    });

    test('and whose check failed on the way is no failure', () async {
      // SAVEPOINT cannot be prepared (1295), and runs as text then.
      final failed = <Object>[];
      await db.transaction((tx) async {
        insert(tx, [1], failed);
        unawaited(tx.execute('SAVEPOINT unawaited'));
        insert(tx, [2], failed);
      });
      expect(failed, isEmpty);
      expect(await rows(), [1, 2]);
    });

    test('an error the body waits for and catches does not count', () async {
      final failed = <Object>[];
      await db.transaction((tx) async {
        await tx.execute('INSERT INTO unawaited_statement VALUES (?)', [1]);
        await expectLater(
          tx.execute('INSERT INTO unawaited_statement VALUES (?)', [1]),
          throwsA(duplicate),
        );
        insert(tx, [2], failed);
      });
      expect(failed, isEmpty);
      expect(await rows(), [1, 2]);
    });

    test('fails DB.transaction too', () async {
      final manager = managerOf(db);
      final failed = <Object>[];
      await expectLater(
        manager.transaction(() async {
          for (final id in [1, 1, 2]) {
            unawaited(
              manager
                  .table('unawaited_statement')
                  .insert({'id': id})
                  .then<void>((_) {}, onError: failed.add),
            );
          }
        }),
        throwsA(isA<Exception>()),
      );
      expect(failed, hasLength(2));
      expect(await rows(), isEmpty);
    });

    for (final nested in [false, true]) {
      test('behind the one that failed does not commit by itself, '
          '${nested ? 'nested' : 'flat'}', () async {
        final manager = managerOf(db);
        final failed = <Object>[];
        Future<void> body() async {
          for (final sql in [
            'INSERT INTO unawaited_statement VALUES (1)',
            'INSERT INTO unawaited_statement VALUES (1)',
            // Commits what came before it.
            'ALTER TABLE unawaited_statement ADD COLUMN added INT',
            'TRUNCATE TABLE unawaited_statement',
            'INSERT INTO unawaited_statement VALUES (2)',
          ]) {
            unawaited(
              manager.statement(sql).then<void>((_) {}, onError: failed.add),
            );
          }
        }

        await manager.statement('INSERT INTO unawaited_statement VALUES (9)');
        await manager.transaction(() async {
          await manager.statement('INSERT INTO unawaited_statement VALUES (8)');
          if (nested) {
            await expectLater(
              manager.transaction(body),
              throwsA(isA<UniqueConstraintViolationException>()),
            );
          }
        });
        if (!nested) {
          await expectLater(
            manager.transaction(body),
            throwsA(isA<UniqueConstraintViolationException>()),
          );
        }
        expect(failed, hasLength(4));
        expect(await rows(), [8, 9]);
        final columns = await db.select(
          "SHOW COLUMNS FROM unawaited_statement LIKE 'added'",
        );
        expect(columns, isEmpty);
      });
    }

    test('that commits by itself does so as anywhere: what came before it '
        'stays, though one behind it fails', () async {
      final manager = managerOf(db);
      Future<void> left(List<String> statements) =>
          manager.transaction(() async {
            for (final sql in statements) {
              manager.statement(sql).ignore();
            }
          });
      await left([
        'INSERT INTO unawaited_statement VALUES (1)',
        'ALTER TABLE unawaited_statement COMMENT = "one"',
      ]);
      expect(await rows(), [1]);
      await expectLater(
        left([
          'INSERT INTO unawaited_statement VALUES (2)',
          'ALTER TABLE unawaited_statement COMMENT = "two"',
          'INSERT INTO unawaited_statement VALUES (2)',
          'INSERT INTO unawaited_statement VALUES (3)',
        ]),
        throwsA(isA<UniqueConstraintViolationException>()),
      );
      expect(await rows(), [1, 2]);
    });

    test('is told to the level of its zone before the next has its turn, and '
        'that one asks it', () async {
      final level = _Level();
      final failed = <Object>[];
      await db.transaction((tx) async {
        runZoned(
          () => insert(tx, [1, 1, 2], failed),
          zoneValues: {TransactionLevel.zoneKey: level},
        );
        // The body goes on, so for the driver nothing is lost.
        insert(tx, [3], failed);
        while (failed.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(level.errors.first, isNot(neverSent));
      expect(failed.last, neverSent);
      expect(await rows(), [1, 3]);
    });

    test('is not sent once the body has thrown', () async {
      final failed = <Object>[];
      await expectLater(
        db.transaction<void>((tx) async {
          insert(tx, [1, 2, 3], failed);
          throw StateError('the body');
        }),
        throwsStateError,
      );
      expect(failed, [neverSent, neverSent], reason: 'the first was sent');
      expect(await rows(), isEmpty);
    });

    test('is refused when it comes after the end', () async {
      late QueryExecutor kept;
      late Future<void> late;
      await db.transaction((tx) async {
        kept = tx;
        final first = tx.execute('INSERT INTO unawaited_statement VALUES (?)', [
          1,
        ]);
        late = expectLater(
          first.then(
            (_) =>
                tx.execute('INSERT INTO unawaited_statement VALUES (?)', [2]),
          ),
          throwsA(isA<MySQLClientException>()),
        );
      });
      await late;
      await expectLater(
        kept.select('SELECT 1'),
        throwsA(isA<MySQLClientException>()),
      );
      expect(await rows(), [1]);
    });
  });
}
