@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/mysql_dart.dart'
    show BatchedRead, MySQLConnection, PreparedStmt;
import 'package:test/test.dart';

/// MySQL decides on the type of a parameter when it prepares a statement, and
/// does not again when another process changes the column. Nothing tells so: a
/// kept statement goes on with the old type, for a minute at most.
///
/// Runs when `DARAVEL_TEST_MYSQL` is set, also to a MariaDB, which has no such
/// type and answers rightly from the start.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (url == null || url.isEmpty) {
    test(
      'the age of a kept statement (skipped: DARAVEL_TEST_MYSQL not set)',
      () {},
      skip: true,
    );
    return;
  }

  late MySqlDriver db;
  late MySqlDriver other;

  Future<MySqlDriver> open(int sharedReads) async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final driver = MySqlDriver(
      host: uri.host,
      port: uri.hasPort ? uri.port : 3306,
      database: uri.path.replaceFirst('/', ''),
      username: user.first,
      password: user.length > 1 ? Uri.decodeComponent(user[1]) : null,
      maxConnections: 1,
      sharedReads: sharedReads,
    );
    await driver.connect();
    return driver;
  }

  const ofDay = 'SELECT id FROM kept_age WHERE at = ? ORDER BY id';

  setUp(() async {
    db = await open(8);
    other = await open(0);
    await other.execute('DROP TABLE IF EXISTS kept_age');
    await other.execute(
      'CREATE TABLE kept_age (id INT PRIMARY KEY, at DATETIME)',
    );
    await other.execute(
      "INSERT INTO kept_age VALUES (1, '2026-01-02'), (2, '2026-01-03')",
    );
  });

  tearDown(() async {
    PreparedStmt.debugMaxAge = null;
    await other.execute('DROP TABLE IF EXISTS kept_age');
    await db.close();
    await other.close();
  });

  Future<List<Object?>> day(String text) async => [
    for (final row in await db.select(ofDay, [text])) row['id'],
  ];

  /// As a migration of another process: no word of it reaches [db].
  Future<void> makeText() =>
      other.execute('ALTER TABLE kept_age MODIFY at VARCHAR(30)');

  test('a read compares with the type the column has now', () async {
    PreparedStmt.debugMaxAge = const Duration(milliseconds: 200);
    expect(await day('2026-01-02'), [1]);
    await makeText();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    // The text is '2026-01-02 00:00:00' by now.
    expect(await day('2026-01-02'), isEmpty);
    expect(await day('2026-01-02 00:00:00'), [1]);
  });

  test('and a DELETE takes no row that a new one leaves', () async {
    PreparedStmt.debugMaxAge = const Duration(milliseconds: 200);
    const sql = 'DELETE FROM kept_age WHERE at = ?';
    expect(await db.execute(sql, ['2026-01-05']), 0);
    await makeText();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(await db.execute(sql, ['2026-01-02']), 0);
    expect(await other.select('SELECT id FROM kept_age'), hasLength(2));
  });

  test('and so do reads that go out together', () async {
    PreparedStmt.debugMaxAge = const Duration(milliseconds: 200);
    expect(await day('2026-01-02'), [1]);
    await makeText();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(
      await Future.wait([for (var i = 0; i < 6; i++) day('2026-01-02')]),
      everyElement(isEmpty),
    );
  });

  test('one that comes of age between two reads that go out together is not '
      'closed under the first', () async {
    final uri = Uri.parse(url);
    final user = uri.userInfo.split(':');
    final connection = await MySQLConnection.createConnection(
      host: uri.host,
      port: uri.hasPort ? uri.port : 3306,
      userName: user.first,
      password: Uri.decodeComponent(user.last),
      databaseName: uri.path.replaceFirst('/', ''),
      verifyServerCertificate: false,
    );
    await connection.connect();
    addTearDown(connection.close);
    const statements = ['SELECT ? AS n', 'SELECT ? AS n, 1 AS one'];
    for (final sql in statements) {
      await connection.execute(sql, [0]);
    }
    PreparedStmt.debugMaxAge = const Duration(seconds: 1);
    final reads = [
      for (final (i, sql) in [...statements, ...statements].indexed)
        BatchedRead(sql, [i]),
    ];
    final batch = connection.readTogether();
    expect(batch.add(reads.first), isTrue);
    sleep(const Duration(milliseconds: 1100));
    expect(reads.skip(1).map(batch.add), everyElement(isTrue));
    await batch.send(grace: const Duration(seconds: 5));
    expect([for (final read in reads) read.error], everyElement(isNull));
    expect(
      [for (final read in reads) '${read.result?.rows.single.colAt(0)}'],
      ['0', '1', '2', '3'],
    );
  });

  // So a statement may be prepared again in the middle of a transaction: it
  // means there what it meant before.
  test(
    'a table that a transaction has used stays as it is to its end',
    () async {
      PreparedStmt.debugMaxAge = const Duration(milliseconds: 200);
      late Future<void> change;
      var isChanged = false;
      await db.transaction((tx) async {
        Future<List<Object?>> day() async => [
          for (final row in await tx.select(ofDay, ['2026-01-02'])) row['id'],
        ];
        expect(await day(), [1]);
        change = makeText().whenComplete(() => isChanged = true);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(await day(), [1]);
        expect(isChanged, isFalse);
      });
      await change;
      expect(await day('2026-01-02 00:00:00'), [1]);
    },
  );

  test('a younger one is not prepared again', () async {
    Future<int> prepares() async => int.parse(
      '${(await db.select("SHOW SESSION STATUS LIKE 'Com_stmt_prepare'")).single['Value']}',
    );
    await day('2026-01-02');
    // Its own text is checked by a prepare the first time.
    await prepares();
    final before = await prepares();
    for (var i = 0; i < 20; i++) {
      await day('2026-01-02');
    }
    expect(await prepares(), before);
  });
}
