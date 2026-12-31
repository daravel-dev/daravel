import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:test/test.dart';

/// The text of a date is written from its bytes, eight at a time, where it
/// has the usual form. What comes out is what the same text gives as a string,
/// and what is no date is refused by both.
final class Dated extends Model {
  static final ModelDefinition<Dated> definition = ModelDefinition<Dated>(
    table: 'dated',
    factory: Dated.new,
    timestamps: false,
    casts: {'at': Cast.dateTime, 'day': Cast.date},
  );

  @override
  ModelDefinition<Dated> get modelDefinition => definition;
}

String json(List<Map<String, Object?>> rows) {
  try {
    final response = Response.json(Dated.definition.hydrateAll(rows));
    return utf8.decode((response.body as BytesBody).bytes);
  } on Object catch (error) {
    return 'throws ${error.runtimeType}';
  }
}

/// [text] in both columns, behind [before] other bytes and with one that is no
/// part of it after it, as bytes and as a string.
(String, String) written(List<int> text, [int before = 0]) {
  final bytes = Uint8List(before + text.length + 1)
    ..fillRange(0, before, 0x39)
    ..setAll(before, text)
    ..last = 0x39;
  final end = before + text.length;
  final columns = ColumnTable([
    'at',
    'day',
  ], Uint8List.fromList([CellKind.text, CellKind.text]));
  final string = String.fromCharCodes(text);
  return (
    json(
      ResultBuffer(
        columns,
        1,
        bytes,
        Int32List.fromList([before, end, before, end]),
      ),
    ),
    json(
      ColumnRows(
        ['at', 'day'],
        [
          [string, string],
        ],
      ),
    ),
  );
}

void main() {
  test('the usual form', () {
    final (bytes, string) = written('2026-01-02 03:04:05'.codeUnits, 3);
    expect(
      bytes,
      '[{"at":"2026-01-02T03:04:05.000000Z",'
      '"day":"2026-01-02T00:00:00.000000Z"}]',
    );
    expect(string, bytes);
  });

  test('every ASCII byte at every place of a date', () {
    var dates = 0;
    for (final date in [
      '2026-01-02 03:04:05',
      '2024-02-29T23:59:59',
      '1900-02-28 19:00:00',
      '0000-12-31 09:59:09',
    ]) {
      for (var at = 0; at < date.length; at++) {
        for (var byte = 0; byte < 0x80; byte++) {
          final text = [...date.codeUnits]..[at] = byte;
          final (bytes, string) = written(text, at % 9);
          expect(bytes, string, reason: '${String.fromCharCodes(text)} $byte');
          if (!bytes.startsWith('throws')) {
            dates++;
          }
        }
      }
    }
    expect(dates, greaterThan(300));
  });

  test('every day of the calendar, and those that are none', () {
    for (final year in [0, 1, 1900, 2000, 2023, 2024, 9999]) {
      for (var month = 0; month <= 13; month++) {
        for (var day = 0; day <= 32; day++) {
          String two(int value) => '$value'.padLeft(2, '0');
          final text =
              '${'$year'.padLeft(4, '0')}-${two(month)}-${two(day)} 10:20:30';
          final (bytes, string) = written(text.codeUnits);
          expect(bytes, string, reason: text);
        }
      }
    }
  });

  test('random times, forms and lengths', () {
    final random = Random(38);
    String some(int below) => '${random.nextInt(below)}'.padLeft(2, '0');
    for (var i = 0; i < 20000; i++) {
      var text =
          '20${some(100)}-${some(14)}-${some(33)}'
          '${random.nextBool() ? ' ' : 'T'}${some(26)}:${some(62)}:${some(62)}';
      text = switch (random.nextInt(8)) {
        0 => '$text.${random.nextInt(1000000)}',
        1 => text.substring(0, random.nextInt(20)),
        2 => '$text${'Z+0.'[random.nextInt(4)]}',
        _ => text,
      };
      final (bytes, string) = written(text.codeUnits, random.nextInt(9));
      expect(bytes, string, reason: text);
    }
  });
}
