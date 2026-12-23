// Daravel's own (not part of mysql_dart): the numbers of a row read as
// numbers are the ones its text spells.
// @dart=3.6
import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/exception.dart';
import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/column_utils.dart';
import 'package:daravel_mysql/src/wire/src/mysql_protocol/row_reader.dart';
import 'package:test/test.dart';

MySQLColumnDefinitionPacket _column(int type,
        {bool unsigned = false, int length = 20}) =>
    MySQLColumnDefinitionPacket(
      catalog: 'def',
      schema: '',
      table: '',
      orgTable: '',
      name: 'n',
      orgName: '',
      charset: 63,
      columnLength: length,
      type: MySQLColumnType.create(type),
      flags: unsigned ? 0x20 : 0,
      decimals: 0,
    );

/// [value] as a reader of the text would have it.
Object? _parsed(Object? value) =>
    value is String ? int.tryParse(value) ?? BigInt.tryParse(value) : value;

void main() {
  group('binary protocol', () {
    const sizes = {0x01: 1, 0x02: 2, 0x0d: 2, 0x03: 4, 0x09: 4, 0x08: 8};
    sizes.forEach((type, size) {
      for (final unsigned in [false, true]) {
        test('integers of type $type${unsigned ? ', unsigned' : ''}', () {
          final column = _column(type, unsigned: unsigned);
          final bits = size * 8;
          for (final value in [
            0,
            1,
            -1,
            for (var i = 0; i < bits; i++) ...[
              1 << i,
              (1 << i) - 1,
              -(1 << i),
              0x5a5a5a5a5a5a5a5a >> i,
            ],
          ]) {
            final cell = ByteData(8)..setInt64(0, value, Endian.little);
            // The row does not start the buffer, and more follows it.
            final buffer = Uint8List.fromList([
              9, 9, 9, //
              0, 0, ...cell.buffer.asUint8List(0, size),
              7,
            ]);
            List<dynamic> read({required bool numbers}) =>
                readBinaryRow(buffer, 3, buffer.length - 1, [column], null,
                    numbers: numbers);
            final text = read(numbers: false).single;
            final number = read(numbers: true).single;
            expect(text, isA<String>());
            expect(_parsed(number), _parsed(text), reason: '$value');
            final fits = int.tryParse(text as String) != null;
            expect(number, fits ? isA<int>() : text, reason: '$value');
          }
        });
      }
    });

    test('FLOAT and DOUBLE', () {
      for (final value in [
        0.0, -0.0, 1.5, 0.1, -1e300, 5e-324, 1.7976931348623157e308, //
        3.4028234663852886e38, 1 / 3,
      ]) {
        final wide = ByteData(8)..setFloat64(0, value, Endian.little);
        final narrow = ByteData(4)..setFloat32(0, value, Endian.little);
        for (final (type, cell) in [(0x05, wide), (0x04, narrow)]) {
          final row = Uint8List.fromList([0, 0, ...cell.buffer.asUint8List()]);
          final columns = [_column(type)];
          final text = readBinaryRow(row, 0, row.length, columns, null).single;
          final number =
              readBinaryRow(row, 0, row.length, columns, null, numbers: true)
                  .single as double;
          expect(number.compareTo(double.parse(text as String)), 0,
              reason: '$value as type $type');
        }
      }
    });

    test('TINYINT(1) and a number cut short are as without numbers', () {
      final row = Uint8List.fromList([0, 0, 0xff]);
      expect(
          readBinaryRow(row, 0, 3, [_column(1, length: 1)], null,
              numbers: true),
          ['-1']);
      expect(() => readBinaryRow(row, 0, 3, [_column(2)], null, numbers: true),
          throwsA(isA<MySQLProtocolException>()));
    });
  });

  group('text protocol', () {
    Object? read(String text, {bool integers = true}) {
      final row = Uint8List.fromList(
          [9, text.length, ...latin1.encode(text), 0x31, 0x31]);
      return readTextRow(row, 1, row.length, [false], integers: [integers])
          .single;
    }

    test('an integer of up to 18 digits is an int', () {
      for (final text in [
        '0', '7', '-1', '-0', '00042', '2024', '0000', //
        '999999999999999999', '-999999999999999999',
      ]) {
        expect(read(text), int.parse(text), reason: text);
        expect(read(text, integers: false), text);
      }
    });

    test('anything else stays text', () {
      for (final text in [
        '', '-', '--1', '+1', '1.0', '1e3', ' 1', '1 ', '1x', '0x10', //
        '9223372036854775807', '9223372036854775808',
        '-9223372036854775808', '18446744073709551615',
        '00000000000000000042', 'é',
      ]) {
        expect(read(text), text == 'é' ? '\u{fffd}' : text, reason: text);
      }
    });
  });

  test('the integer columns', () {
    for (final type in [0x01, 0x02, 0x03, 0x08, 0x09, 0x0d]) {
      expect(columnIsInteger(_column(type)), isTrue, reason: '$type');
    }
    expect(columnIsInteger(_column(0x01, length: 1)), isFalse);
    for (final type in [0x04, 0x05, 0x07, 0x0a, 0x0c, 0xf6, 0xfc, 0xfd]) {
      expect(columnIsInteger(_column(type)), isFalse, reason: '$type');
    }
  });
}
