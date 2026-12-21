// Daravel's own test, not upstream's (see lib/src/wire/VENDORED.md).
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/column_utils.dart';
import 'package:test/test.dart';

/// A column of [type] in [charset] (63 is `binary`), with [flags].
MySQLColumnDefinitionPacket _col(int type, int charset, {int flags = 0}) =>
    MySQLColumnDefinitionPacket(
      catalog: 'def',
      schema: 'db',
      table: 't',
      orgTable: 't',
      name: 'c',
      orgName: 'c',
      charset: charset,
      columnLength: 16,
      type: MySQLColumnType.create(type),
      flags: flags,
      decimals: 0,
    );

/// A UUID in `BINARY(16)`: six of its bytes are not valid UTF-8 (#522).
final Uint8List _uuid = Uint8List.fromList([
  0x0B, 0x9A, 0x2F, 0x8E, 0x5C, 0x1D, 0x4C, 0x47, //
  0x9A, 0x3E, 0x2F, 0x0D, 0x6C, 0x7B, 0x8A, 0x91,
]);

const int _utf8mb4 = 255;
const int _enumFlag = 0x100;
const int _setFlag = 0x800;

/// `BINARY(n)` and `VARBINARY(n)` (STRING and VAR_STRING in the binary
/// character set) come back as bytes in both protocols, as BLOB does, and
/// so do ENUM and SET of `CHARACTER SET binary`; CHAR, VARCHAR, ENUM and
/// SET in a text character set stay text (#522).
void main() {
  final binary = [
    ('BINARY', _col(mysqlColumnTypeString, mysqlBinaryCollationId)),
    ('VARBINARY', _col(mysqlColumnTypeVarString, mysqlBinaryCollationId)),
    ('VARCHAR in binary', _col(mysqlColumnTypeVarChar, mysqlBinaryCollationId)),
    ('BLOB', _col(mysqlColumnTypeBlob, mysqlBinaryCollationId)),
    // ENUM and SET of `CHARACTER SET binary`: the server sends them as
    // STRING with the ENUM or SET flag, in the binary character set.
    (
      'ENUM in binary',
      _col(mysqlColumnTypeString, mysqlBinaryCollationId, flags: _enumFlag),
    ),
    (
      'SET in binary',
      _col(mysqlColumnTypeString, mysqlBinaryCollationId, flags: _setFlag),
    ),
  ];
  final text = [
    ('CHAR', _col(mysqlColumnTypeString, _utf8mb4)),
    ('VARCHAR', _col(mysqlColumnTypeVarString, _utf8mb4)),
    ('a _bin collation', _col(mysqlColumnTypeVarString, 46, flags: 0x80)),
    ('ENUM', _col(mysqlColumnTypeString, _utf8mb4, flags: _enumFlag)),
    ('SET', _col(mysqlColumnTypeString, _utf8mb4, flags: _setFlag)),
    ('TEXT', _col(mysqlColumnTypeBlob, _utf8mb4)),
  ];

  // One length-encoded value (shorter than 251 bytes).
  Uint8List lengthEncoded(List<int> bytes) =>
      Uint8List.fromList([bytes.length, ...bytes]);
  // A binary-protocol row of one column: header, null bitmap, value.
  Uint8List binaryRow(List<int> bytes) =>
      Uint8List.fromList([0x00, 0x00, ...lengthEncoded(bytes)]);

  group('bytes', () {
    for (final (name, col) in binary) {
      test('$name: text protocol', () {
        final row = MySQLResultSetRowPacket.decode(lengthEncoded(_uuid), [col]);
        expect(row.values.single, isA<Uint8List>());
        expect(row.values.single, _uuid);
      });

      test('$name: binary protocol (prepared statements)', () {
        final row = MySQLBinaryResultSetRowPacket.decode(binaryRow(_uuid), [
          col,
        ]);
        expect(row.values.single, isA<Uint8List>());
        expect(row.values.single, _uuid);
      });

      test('$name: the lists the connection computes once', () {
        expect(columnShouldBeBinary(col), isTrue);
        expect(columnShouldBeTextual(col), isFalse);
      });
    }
  });

  group('text', () {
    final ola = [0x6F, 0x6C, 0xC3, 0xA1];
    for (final (name, col) in text) {
      test('$name: both protocols', () {
        expect(
          MySQLResultSetRowPacket.decode(lengthEncoded(ola), [
            col,
          ]).values.single,
          'olá',
        );
        expect(
          MySQLBinaryResultSetRowPacket.decode(binaryRow(ola), [
            col,
          ]).values.single,
          'olá',
        );
        expect(columnShouldBeBinary(col), isFalse);
      });
    }
  });

  test('numbers and dates, sent in the binary character set, stay as '
      'they were', () {
    final decimal = _col(mysqlColumnTypeNewDecimal, mysqlBinaryCollationId);
    expect(columnShouldBeBinary(decimal), isFalse);
    expect(
      MySQLResultSetRowPacket.decode(lengthEncoded('12.50'.codeUnits), [
        decimal,
      ]).values.single,
      '12.50',
    );
    expect(
      MySQLBinaryResultSetRowPacket.decode(binaryRow('12.50'.codeUnits), [
        decimal,
      ]).values.single,
      '12.50',
    );
    // The text protocol sends every number and date as text in the binary
    // character set: it stays text, decided per column or from the lists
    // the connection computes once.
    for (final type in [
      mysqlColumnTypeNewDecimal,
      mysqlColumnTypeDecimal,
      mysqlColumnTypeLongLong,
      mysqlColumnTypeDouble,
      mysqlColumnTypeDate,
      mysqlColumnTypeDateTime,
      mysqlColumnTypeTime,
      mysqlColumnTypeYear,
    ]) {
      final col = _col(type, mysqlBinaryCollationId);
      for (final lists in [
        null,
        [columnShouldBeBinary(col)],
      ]) {
        final value = MySQLResultSetRowPacket.decode(
          lengthEncoded('12.50'.codeUnits),
          [col],
          binaryColumns: lists,
        ).values.single;
        expect(value, isA<String>(), reason: 'type $type');
        expect(value, '12.50', reason: 'type $type');
      }
    }
    final json = _col(mysqlColumnTypeJson, mysqlBinaryCollationId);
    expect(
      MySQLBinaryResultSetRowPacket.decode(binaryRow('{"a":1}'.codeUnits), [
        json,
      ]).values.single,
      '{"a":1}',
    );
  });
}
