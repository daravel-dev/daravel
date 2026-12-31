@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`
/// (MySQL or MariaDB); skipped without it.
final String? _url = Platform.environment['DARAVEL_TEST_MYSQL'];

/// What `insertGetId()` of the driver gives, and what it refuses.
void main() {
  final skip = (_url ?? '').isEmpty ? 'DARAVEL_TEST_MYSQL is not set' : null;
  group('insertGetId()', skip: skip, () {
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
      for (final (table, key) in [
        ('inserted_key', 'BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY'),
        ('inserted_no_key', 'INT'),
      ]) {
        await db.execute('DROP TABLE IF EXISTS $table');
        await db.execute('CREATE TABLE $table (id $key, a INT)');
        addTearDown(() => db.execute('DROP TABLE $table'));
      }
    });

    const insert = 'INSERT INTO inserted_key (a) VALUES (?)';

    test('gives the key as a read of the column gives it', () async {
      expect(await db.insertGetId(insert, [1]), 1);
      expect(
        await db.transaction((tx) => tx.insertGetId(insert, [2])),
        allOf(isA<int>(), 2),
      );
      await db.execute(
        'INSERT INTO inserted_key VALUES (9223372036854775807, 3)',
      );
      final beyond = await db.insertGetId(insert, [4]);
      expect(beyond, BigInt.parse('9223372036854775808'));
      final rows = await db.select('SELECT id FROM inserted_key WHERE a = ?', [
        4,
      ]);
      expect(rows.single['id'], beyond);
    });

    test('gives null where the database makes no key', () async {
      expect(
        await db.insertGetId('INSERT INTO inserted_no_key VALUES (?, ?)', [
          7,
          1,
        ]),
        isNull,
      );
    });

    test('of a transaction that has ended is refused in its future, and '
        'nothing is written', () async {
      late QueryExecutor ended;
      await db.transaction((tx) async => ended = tx);
      final refused = ended.insertGetId(insert, [1]);
      await expectLater(
        refused,
        throwsA(
          isA<MySQLClientException>().having(
            (e) => e.message,
            'message',
            contains('came too late'),
          ),
        ),
      );
      expect(await db.select('SELECT id FROM inserted_key'), isEmpty);
    });
  });
}
