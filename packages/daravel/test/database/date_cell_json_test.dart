import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:daravel/src/http/json_utf8_writer.dart';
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

  test('is written from its bytes, and no value made of it', () {
    final tally = JsonModelTally.instance..clear();
    written('2026-01-02 03:04:05'.codeUnits, 3);
    written('2024-02-29T23:59:59'.codeUnits);
    expect(tally.values, 0);
  });

  test('two results by turns: each is looked at once', () {
    List<Dated> rows(int kind, List<int> cell) => Dated.definition.hydrateAll(
      ResultBuffer(
        ColumnTable(['day'], Uint8List.fromList([kind])),
        20,
        Uint8List.fromList([for (var i = 0; i < 20; i++) ...cell]),
        Int32List.fromList([
          for (var i = 0; i < 20; i++) ...[
            i * cell.length,
            (i + 1) * cell.length,
          ],
        ]),
      ),
    );
    final texts = rows(CellKind.text, '2026-01-02 03:04:05'.codeUnits);
    final days = rows(CellKind.pgDate, [0, 0, 0, 1]);
    final tally = JsonModelTally.instance..clear();
    final answer = Response.json([
      for (var i = 0; i < 20; i++) ...[texts[i], days[i]],
    ]);
    expect(tally.plans, 2);
    expect(
      utf8.decode((answer.body as BytesBody).bytes),
      jsonEncode([
        for (var i = 0; i < 20; i++) ...[
          {'day': '2026-01-02T00:00:00.000000Z'},
          {'day': '2000-01-02T00:00:00.000000Z'},
        ],
      ]),
    );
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

  group('as the wire has it', () {
    /// [cells] of [kind] as `at` and `day`, by the bytes and by the values.
    (String, String) sent(int kind, List<List<int>> cells) {
      final bytes = BytesBuilder();
      final places = <int>[];
      for (final cell in cells) {
        final start = bytes.length;
        bytes.add(cell);
        places.addAll([start, bytes.length, start, bytes.length]);
      }
      final models = Dated.definition.hydrateAll(
        ResultBuffer(
          ColumnTable(['at', 'day'], Uint8List.fromList([kind, kind])),
          cells.length,
          bytes.takeBytes(),
          Int32List.fromList(places),
        ),
      );
      String body(Object? value) {
        try {
          return utf8.decode((Response.json(value).body as BytesBody).bytes);
        } on FormatException {
          return 'throws';
        }
      }

      final before = JsonModelTally.instance.direct;
      final written = body(models);
      if (written != 'throws') {
        expect(JsonModelTally.instance.direct, before + cells.length);
      }
      return (written, body([for (final model in models) model.toJson()]));
    }

    List<int> int64(int value) =>
        (ByteData(8)..setInt64(0, value)).buffer.asUint8List();
    List<int> int32(int value) =>
        (ByteData(4)..setInt32(0, value)).buffer.asUint8List();
    List<int> mysql(
      int year,
      int month,
      int day, [
      List<int> time = const [],
      int? micros,
    ]) => [
      year & 0xFF,
      year >> 8,
      month,
      day,
      ...time,
      if (micros != null)
        for (var i = 0; i < 32; i += 8) (micros >> i) & 0xFF,
    ];
    const day = 86400000000;

    test('the usual ones', () {
      const at = '"at":"2026-01-02T03:04:05';
      const start = '"day":"2026-01-02T00:00:00.000000Z"}';
      final moment =
          DateTime.utc(2026, 1, 2, 3, 4, 5).microsecondsSinceEpoch -
          DateTime.utc(2000).microsecondsSinceEpoch;
      for (final kind in [CellKind.pgTimestamp, CellKind.pgTimestampTz]) {
        expect(
          sent(kind, [int64(moment), int64(moment + 60700)]).$1,
          '[{$at.000000Z",$start,{$at.060700Z",$start]',
        );
      }
      final midnight = '[{"at":"2026-01-02T00:00:00.000000Z",$start]';
      expect(sent(CellKind.pgDate, [int32(moment ~/ day)]).$1, midnight);
      expect(sent(CellKind.mysqlDate, [mysql(2026, 1, 2)]).$1, midnight);
      expect(sent(CellKind.mysqlDateTime, [mysql(2026, 1, 2)]).$1, midnight);
      const time = [3, 4, 5];
      expect(
        sent(CellKind.mysqlDateTime, [
          mysql(2026, 1, 2, time),
          mysql(2026, 1, 2, time, 123456),
        ]).$1,
        '[{$at.000000Z",$start,{$at.123456Z",$start]',
      );
      // A DATETIME(3) has three digits.
      expect(
        sent(CellKind.mysqlDateTime + 3, [
          mysql(2026, 1, 2, time),
          mysql(2026, 1, 2, time, 123456),
        ]).$1,
        '[{$at.000000Z",$start,{$at.123000Z",$start]',
      );
    });

    test('one moment behind another that differs in one part', () {
      final first = DateTime.utc(2024, 2, 3, 4, 5, 6, 7, 8);
      final moments = [
        first,
        first,
        for (final next in [
          first.copyWith(year: 1924),
          first.copyWith(month: 3),
          first.copyWith(day: 4),
          first.copyWith(hour: 5),
          first.copyWith(minute: 6),
          first.copyWith(second: 7),
          first.copyWith(millisecond: 8),
          first.copyWith(microsecond: 9),
          first.copyWith(microsecond: 108),
        ]) ...[next, first],
      ];
      final start = DateTime.utc(2000).microsecondsSinceEpoch;
      final models = Dated.definition.hydrateAll(
        ResultBuffer(
          ColumnTable(['at'], Uint8List.fromList([CellKind.pgTimestamp])),
          moments.length,
          Uint8List.fromList([
            for (final moment in moments)
              ...int64(moment.microsecondsSinceEpoch - start),
          ]),
          Int32List.fromList([
            for (var i = 0; i < moments.length; i++) ...[8 * i, 8 * i + 8],
          ]),
        ),
      );
      expect(
        utf8.decode((Response.json(models).body as BytesBody).bytes),
        jsonEncode([
          for (final moment in moments) {'at': moment.toIso8601String()},
        ]),
      );
    });

    test('PostgreSQL: random moments, and the first and last there are', () {
      final random = Random(38);
      const first = -730119 * day, last = 2921940 * day - 1;
      final moments = [
        for (final edge in [0, first, last])
          for (var by = -2; by <= 2; by++)
            for (final unit in [1, 1000000, day]) edge + by * unit,
        for (var i = 0; i < 6000; i++)
          first +
              random.nextInt(3652059) * day +
              random.nextInt(86400) * 1000000 +
              (random.nextBool() ? 0 : random.nextInt(1000000)),
      ];
      for (final kind in [CellKind.pgTimestamp, CellKind.pgTimestampTz]) {
        for (final moment in moments) {
          final (written, value) = sent(kind, [int64(moment)]);
          expect(written, value, reason: '$moment');
        }
      }
      for (final moment in moments) {
        final cell = int32((moment - moment % day) ~/ day);
        final (written, value) = sent(CellKind.pgDate, [cell]);
        expect(written, value, reason: '$cell');
      }
    });

    test(
      'MySQL: every day of seven years, and random times of every precision',
      () {
        for (final year in [0, 1, 1900, 2000, 2023, 2024, 9999]) {
          for (var month = 1; month <= 12; month++) {
            for (var day = 1; day <= 31; day++) {
              final cell = mysql(year, month, day, [23, 59, 58]);
              final (written, value) = sent(CellKind.mysqlDateTime, [cell]);
              expect(written, value, reason: '$cell');
            }
          }
        }
        final random = Random(38);
        for (var i = 0; i < 12000; i++) {
          final cell = mysql(
            1 + random.nextInt(9999),
            1 + random.nextInt(12),
            1 + random.nextInt(31),
            [
              if (random.nextInt(8) > 0) ...[
                random.nextInt(24),
                random.nextInt(60),
                random.nextInt(60),
              ],
            ],
          );
          if (cell.length == 7 && random.nextBool()) {
            cell.addAll(mysql(0, 0, 0, [], random.nextInt(1000000)).skip(4));
          }
          final kind = CellKind.mysqlDate + random.nextInt(8);
          final (written, value) = sent(kind, [cell]);
          expect(written, value, reason: '$kind $cell');
        }
      },
    );
  });
}
