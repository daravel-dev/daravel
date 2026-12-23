@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A body that ends its own transaction with SQL: what it does then would be
/// committed at once, also when it fails. Runs when `DARAVEL_TEST_MYSQL` is
/// set.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test('skipped: DARAVEL_TEST_MYSQL not set', () {}, skip: true);
    return;
  }
  const table = 'ended_by_body';
  late MySqlDriver driver;
  setUp(() async {
    final uri = Uri.parse(url);
    final [username, secret] = uri.userInfo.split(':');
    driver = MySqlDriver(
      host: uri.host,
      port: uri.port,
      database: uri.path.substring(1),
      username: username,
      password: Uri.decodeComponent(secret),
      allowPublicKeyRetrieval: true,
      maxConnections: 1,
    );
    await driver.connect();
    await driver.execute('DROP TABLE IF EXISTS $table');
    await driver.execute('CREATE TABLE $table (id INT) ENGINE=InnoDB');
  });
  tearDown(() async {
    await driver.execute('DROP TABLE IF EXISTS $table');
    await driver.close();
  });

  Future<List<Object?>> rows() async => [
    for (final row in await driver.select('SELECT id FROM $table ORDER BY id'))
      row['id'],
  ];

  for (final (end, isScript, kept) in [
    ('ROLLBACK', false, <int>[]),
    ('COMMIT', false, [1]),
    ('/* a */ rollback work', false, <int>[]),
    ('ROLLBACK', true, <int>[]),
    ('SELECT 1; COMMIT', true, [1]),
  ]) {
    test(
      'nothing is written after ${isScript ? 'the script ' : ''}$end',
      () async {
        final mine = StateError('mine');
        Object? refused;
        await expectLater(
          driver.transaction((tx) async {
            await tx.execute('INSERT INTO $table VALUES (?)', [1]);
            if (isScript) {
              await (tx as UnpreparedExecutor).unprepared(end);
            } else {
              await tx.execute(end);
            }
            try {
              await tx.execute('INSERT INTO $table VALUES (?)', [2]);
            } catch (error) {
              refused = error;
            }
            throw mine;
          }),
          throwsA(same(mine)),
        );
        expect(refused, isNotNull);
        expect(await rows(), kept);
      },
    );
  }

  test('nor after a script that ended it and then failed', () async {
    Object? refused;
    await driver.transaction((tx) async {
      await tx.execute('INSERT INTO $table VALUES (?)', [1]);
      await expectLater(
        (tx as UnpreparedExecutor).unprepared('COMMIT; SELECT * FROM no_such'),
        throwsA(isA<MySQLServerException>()),
      );
      try {
        await tx.execute('INSERT INTO $table VALUES (?)', [2]);
      } catch (error) {
        refused = error;
      }
    });
    expect(refused, isNotNull);
    expect(await rows(), [1]);
  });

  test('a body that began another goes on in it', () async {
    await driver.transaction((tx) async {
      await tx.execute('INSERT INTO $table VALUES (?)', [1]);
      await tx.execute('COMMIT');
      await tx.execute('START TRANSACTION');
      await tx.execute('INSERT INTO $table VALUES (?)', [2]);
    });
    expect(await rows(), [1, 2]);
  });

  test('ROLLBACK TO a savepoint and AND CHAIN end nothing', () async {
    await driver.transaction((tx) async {
      await tx.execute('SAVEPOINT a');
      await tx.execute('INSERT INTO $table VALUES (?)', [1]);
      await tx.execute('ROLLBACK TO SAVEPOINT a');
      await tx.execute('INSERT INTO $table VALUES (?)', [2]);
      await tx.execute('COMMIT AND CHAIN');
      await tx.execute('INSERT INTO $table VALUES (?)', [3]);
    });
    expect(await rows(), [2, 3]);
  });

  test('a statement that commits by itself is as before', () async {
    await driver.transaction((tx) async {
      await tx.execute('CREATE TABLE IF NOT EXISTS ${table}_2 (id INT)');
      await tx.execute('DROP TABLE ${table}_2');
      await tx.execute('INSERT INTO $table VALUES (?)', [1]);
    });
    expect(await rows(), [1]);
  });

  for (final (name, before) in [
    ('a text with a COMMIT in it', ["SELECT 'a; COMMIT'"]),
    ('a transaction begun by hand', ['COMMIT', 'START TRANSACTION']),
  ]) {
    test('and it is so after $name', () async {
      await driver.transaction((tx) async {
        for (final sql in before) {
          await tx.execute(sql);
        }
        await tx.execute('CREATE TABLE IF NOT EXISTS ${table}_2 (id INT)');
        await tx.execute('DROP TABLE ${table}_2');
        await tx.execute('INSERT INTO $table VALUES (?)', [1]);
      });
      expect(await rows(), [1]);
    });
  }
}
