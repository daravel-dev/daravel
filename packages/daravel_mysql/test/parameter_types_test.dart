import 'dart:convert';

import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// Each execution of a prepared statement names the types of its values, as
/// PDO does, also when they are those of the last time: a proxy may keep them
/// for the text of the query, which other statements have as well.
void main() {
  late FakeMySql server;
  late MySqlDriver db;

  setUp(() async {
    server = await FakeMySql.start();
    addTearDown(server.close);
    db = MySqlDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'd',
      username: 'u',
      password: 'p',
      maxConnections: 1,
      statementTimeoutMode: StatementTimeoutMode.client,
    );
    addTearDown(db.close);
    await db.connect();
  });

  test('every execution has the types of its parameters', () async {
    for (var n = 1; n <= 4; n++) {
      expect(await db.select('SELECT ? AS n', [n]), [
        {'n': n},
      ]);
    }
    await Future.wait([
      for (var n = 5; n <= 9; n++) db.select('SELECT ? AS n', [n]),
    ]);
    expect(server.asked, containsAll([for (var n = 1; n <= 9; n++) n]));
    expect(server.typed.length, greaterThanOrEqualTo(9));
    expect(server.typed, everyElement(isTrue));
  });

  test('a BigInt that a BIGINT UNSIGNED holds is sent as one, any other as '
      'text', () async {
    List<int> text(String digits) => [
      0xfd,
      0,
      digits.length,
      ...ascii.encode(digits),
    ];
    for (final (digits, sent) in [
      // The type and its flag "unsigned", then the lowest byte first.
      ('9223372036854775808', [0x08, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x80]),
      ('9223372036854775809', [0x08, 0x80, 1, 0, 0, 0, 0, 0, 0, 0x80]),
      ('18446744073709551615', [0x08, 0x80, ...List.filled(8, 0xff)]),
      ('18446744073709551616', text('18446744073709551616')),
      ('9223372036854775807', text('9223372036854775807')),
      ('-9223372036854775809', text('-9223372036854775809')),
      ('7', text('7')),
    ]) {
      await db.select('SELECT ? AS n', [BigInt.parse(digits)]);
      expect(server.values.last, sent, reason: digits);
    }
  });
}
