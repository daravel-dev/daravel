@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

/// A measurement, not a contract: what arrives when a `BINARY`, `VARBINARY`
/// or `BLOB` column is read, and what is stored when bytes are bound to one.
/// Every line it prints starts with `binary_probe |`. Runs only with
/// `DARAVEL_TEST_MYSQL`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  const mark = 'binary_probe |';

  String hex(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();

  /// What a value read from the driver is, and its bytes as far as they can
  /// be told: of a list as they are, of a string both as code units and as
  /// its UTF-8 encoding.
  String describe(Object? value) {
    if (value == null) {
      return 'null';
    }
    if (value is List<int>) {
      return '${value.runtimeType} bytes=${hex(value)}';
    }
    if (value is String) {
      final units = value.codeUnits;
      final latin = units.every((u) => u < 256) ? hex(units) : 'not-latin1';
      return 'String length=${value.length} '
          'codeUnits=${units.map((u) => u.toRadixString(16)).join(',')} '
          'asLatin1=$latin asUtf8=${hex(utf8.encode(value))}';
    }
    return '${value.runtimeType} $value';
  }

  group('MySQL', () {
    late Application app;
    setUp(() async {
      final uri = Uri.parse(url!);
      final user = uri.userInfo.split(':');
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_CONNECTION': 'mysql',
            'DB_HOST': uri.host,
            'DB_PORT': '${uri.port}',
            'DB_DATABASE': uri.path.replaceFirst('/', ''),
            'DB_USERNAME': user.first,
            'DB_PASSWORD': user.length > 1 ? user[1] : '',
          })
          .withLogLevel(LogLevel.critical)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .create();
      await app.boot();
      await app.run(() async {
        await DB.statement('DROP TABLE IF EXISTS binary_probe');
        await DB.statement(
          'CREATE TABLE binary_probe ('
          'id INT PRIMARY KEY, label VARCHAR(40) NOT NULL, '
          'b16 BINARY(16) NULL, vb VARBINARY(255) NULL, blb BLOB NULL)',
        );
      });
    });
    tearDown(() async {
      await app.run(() => DB.statement('DROP TABLE IF EXISTS binary_probe'));
      await app.shutdown();
    });

    test('what is read from, and stored in, binary columns', () async {
      // Stored by SQL literals, so what is in the table is known.
      const stored = <(int, String, String)>[
        (1, 'ascii', '6162636465666768696A6B6C6D6E6F70'),
        (2, 'low bytes', '000102030405060708090A0B0C0D0E0F'),
        (3, 'valid utf8', 'C3A9E282ACF09F98802020202020202020'),
        (4, 'invalid utf8', 'FF80FEC328A0E28200112233445566FF'),
        (5, 'uuid', '0B9A2F8E5C1D4C479A3E2F0D6C7B8A91'),
      ];
      final lines = <String>[];
      await app.run(() async {
        final version =
            (await DB.select('SELECT VERSION() AS v')).single['v']! as String;
        for (final (id, label, bytes) in stored) {
          final sixteen = bytes.substring(0, 32);
          await DB.statement(
            "INSERT INTO binary_probe (id, label, b16, vb, blb) VALUES "
            "($id, '$label', UNHEX('$sixteen'), UNHEX('$bytes'), "
            "UNHEX('$bytes'))",
          );
        }
        // Read without a binding, and with one.
        for (final (how, rows) in [
          (
            'plain',
            await DB.select(
              'SELECT id, label, b16, vb, blb, HEX(b16) AS hb16, '
              'HEX(vb) AS hvb, HEX(blb) AS hblb FROM binary_probe ORDER BY id',
            ),
          ),
          (
            'bound',
            await DB.select(
              'SELECT id, label, b16, vb, blb, HEX(b16) AS hb16, '
              'HEX(vb) AS hvb, HEX(blb) AS hblb FROM binary_probe '
              'WHERE id > ? ORDER BY id',
              [0],
            ),
          ),
        ]) {
          for (final row in rows) {
            for (final (column, stored) in [
              ('b16', 'hb16'),
              ('vb', 'hvb'),
              ('blb', 'hblb'),
            ]) {
              lines.add(
                '$mark $version | read $how | ${row['label']} | $column | '
                'stored=${row[stored]} | ${describe(row[column])}',
              );
            }
          }
        }
        // Written with a binding of bytes, then read back as HEX.
        final bytes = Uint8List.fromList([
          0xFF, 0x80, 0xFE, 0x00, 0x01, 0xC3, 0x28, 0xA0, //
          0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x7F,
        ]);
        for (final (id, what, value) in <(int, String, Object)>[
          (10, 'Uint8List', bytes),
          (11, 'List<int>', bytes.toList()),
          (12, 'String ascii', 'abcdefghijklmnop'),
        ]) {
          try {
            await DB.statement(
              'INSERT INTO binary_probe (id, label, b16, vb, blb) '
              'VALUES (?, ?, ?, ?, ?)',
              [id, what, value, value, value],
            );
            final back = (await DB.select(
              'SELECT HEX(b16) AS hb16, HEX(vb) AS hvb, HEX(blb) AS hblb '
              'FROM binary_probe WHERE id = ?',
              [id],
            )).single;
            lines.add(
              '$mark $version | write bound $what | intended='
              '${value is List<int> ? hex(value) : hex(utf8.encode(value as String))} '
              '| b16=${back['hb16']} | vb=${back['hvb']} | blb=${back['hblb']}',
            );
          } on Object catch (error) {
            lines.add(
              '$mark $version | write bound $what | THROWS '
              '${error.runtimeType}: ${'$error'.split('\n').first}',
            );
          }
        }
        // Found by a binding of bytes?
        for (final (what, value) in <(String, Object)>[
          ('Uint8List', bytes),
          ('List<int>', bytes.toList()),
        ]) {
          try {
            final found = await DB.select(
              'SELECT COUNT(*) AS n FROM binary_probe WHERE b16 = ?',
              [value],
            );
            lines.add(
              '$mark $version | where b16 = ? ($what) | '
              'rows=${found.single['n']}',
            );
          } on Object catch (error) {
            lines.add(
              '$mark $version | where b16 = ? ($what) | THROWS '
              '${error.runtimeType}: ${'$error'.split('\n').first}',
            );
          }
        }
      });
      // ignore: avoid_print
      print(lines.join('\n'));
      expect(lines, isNotEmpty);
    });
  }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_MYSQL' : false);
}
