import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'parse_date_time_table.dart';

/// Whether [a] and [b] name the same calendar fields.
bool _sameFields(DateTime a, DateTime b) =>
    a.year == b.year &&
    a.month == b.month &&
    a.day == b.day &&
    a.hour == b.hour &&
    a.minute == b.minute &&
    a.second == b.second &&
    a.millisecond == b.millisecond &&
    a.microsecond == b.microsecond;

/// Runs `parse_date_time_table.dart` with [zone] as `TZ`: per input, its
/// reading by the 1.28 parser and by the current one, or null where the
/// platform does not take that `TZ`.
Future<Map<String, (String?, String?)>?> _readingsUnder(
  String zone, {
  bool generated = false,
}) async {
  final result = await Process.run(
    Platform.resolvedExecutable,
    [
      'run',
      '--packages=${Isolate.packageConfigSync!.toFilePath()}',
      p.join(
        Directory.current.path,
        'test',
        'database',
        'parse_date_time_table.dart',
      ),
      if (generated) '--generated',
    ],
    environment: {'TZ': zone},
  );
  expect(result.exitCode, 0, reason: '${result.stderr}');
  final readings = {
    for (final line in const LineSplitter().convert(result.stdout as String))
      if (jsonDecode(line) case [
        final String input,
        final String? old,
        final String? now,
      ])
        input: (old, now),
  };
  // The 1.28 parser moved 02:30 on 2026-03-08 in New York to 03:30: if it
  // does not, the process did not take TZ.
  if (zone == 'America/New_York' &&
      readings['2026-03-08 02:30:00']!.$1 != '2026-03-08T03:30:00.000Z') {
    return null;
  }
  return readings;
}

void main() {
  group('parseDateTime reads text as UTC', () {
    test('the forms databases and Model.toJson write', () {
      expect(parseDateTime('2024-01-03'), DateTime.utc(2024, 1, 3));
      expect(
        parseDateTime('2024-01-03 17:15:24'),
        DateTime.utc(2024, 1, 3, 17, 15, 24),
      );
      expect(
        parseDateTime('2024-01-03T17:15:24'),
        DateTime.utc(2024, 1, 3, 17, 15, 24),
      );
      expect(
        parseDateTime('2024-01-03T17:15:24.123456Z'),
        DateTime.utc(2024, 1, 3, 17, 15, 24, 123, 456),
      );
      expect(parseDateTime('2024-01-03T17:15:24Z')!.isUtc, isTrue);
      expect(parseDateTime('2024-01-03 17:15:24')!.isUtc, isTrue);
    });

    test('a fraction past the microsecond is cut off, not rounded', () {
      for (final digits in ['1234567', '12345678', '123456789']) {
        expect(
          parseDateTime('2024-01-03 17:15:24.$digits'),
          DateTime.utc(2024, 1, 3, 17, 15, 24, 123, 456),
          reason: digits,
        );
      }
      expect(
        parseDateTime('2024-01-03T17:15:24.999999999Z'),
        DateTime.utc(2024, 1, 3, 17, 15, 24, 999, 999),
      );
      expect(
        parseDateTime('2024-01-03 17:15:24.1234567891'),
        DateTime.utc(2024, 1, 3, 17, 15, 24, 123, 456),
      );
    });

    test('values out of range carry over, as DateTime.parse has them', () {
      expect(parseDateTime('2024-02-30'), DateTime.utc(2024, 3));
      expect(parseDateTime('2024-01-01 24:00:00'), DateTime.utc(2024, 1, 2));
      expect(parseDateTime('2024-01-01 23:59:60'), DateTime.utc(2024, 1, 2));
    });

    test('offsets, a lone hour, compact forms and six-digit years', () {
      expect(
        parseDateTime('2024-01-03T17:15:24+0700'),
        DateTime.utc(2024, 1, 3, 10, 15, 24),
      );
      expect(
        parseDateTime('2024-01-03 17:15:24 -05:30'),
        DateTime.utc(2024, 1, 3, 22, 45, 24),
      );
      expect(parseDateTime('2024-01-03T17'), DateTime.utc(2024, 1, 3, 17));
      expect(
        parseDateTime('20240103T171524'),
        DateTime.utc(2024, 1, 3, 17, 15, 24),
      );
      expect(parseDateTime('+012024-01-03'), DateTime.utc(12024, 1, 3));
      expect(parseDateTime(' 2024-01-03 '), DateTime.utc(2024, 1, 3));
    });

    test('the ends of the range of DateTime', () {
      expect(
        parseDateTime('+275760-09-13T00:00:00Z'),
        DateTime.fromMillisecondsSinceEpoch(8640000000000000, isUtc: true),
      );
      expect(parseDateTime('+275760-09-13T00:00:00.000001Z'), isNull);
      expect(
        parseDateTime('-271821-04-20T00:00:00Z'),
        DateTime.fromMillisecondsSinceEpoch(-8640000000000000, isUtc: true),
      );
      expect(parseDateTime('-271821-04-19T23:59:59.999999Z'), isNull);
      expect(parseDateTime('+275760-01-01'), DateTime.utc(275760));
      expect(parseDateTime('-271821-12-31'), DateTime.utc(-271821, 12, 31));
      expect(parseDateTime('+290000-01-01'), isNull);
      expect(parseDateTime('-290000-01-01'), isNull);
      expect(parseDateTime('+999999-01-01'), isNull);
      expect(parseDateTime('-999999-01-01'), isNull);
    });

    test('text that is not a date is null', () {
      for (final text in [
        '',
        ' ',
        'now',
        '2024-1-3',
        '2024/01/03',
        '2024-01-03T',
        '2024-01-03 17:15:24.',
        '2024-01-03 17:15:24Zjunk',
        '2024-01-03 17:15:24+7',
        '2024-01-03Z',
        '٢٠٢٤-٠١-٠٣',
      ]) {
        expect(parseDateTime(text), isNull, reason: text);
      }
    });

    test('reads every input as the 1.28 parser did, but for the machine '
        'zone', () {
      final offsets = {
        DateTime(2026).timeZoneOffset,
        DateTime(2026, 7).timeZoneOffset,
      };
      for (final input in [
        ...dateInputs,
        ...compactOffsetLookalikes,
        ...generatedDateInputs(),
      ]) {
        final old = oldParseDateTime(input);
        final now = parseDateTime(input);
        if (old == now) {
          continue;
        }
        // The 1.28 parser built a local DateTime, and the machine's zone
        // either moved its fields (a time the clocks skip) or was applied
        // to a date it took for one with an offset.
        expect(offsets, isNot({Duration.zero}), reason: input);
        final local = DateTime.tryParse(input.trim());
        expect(local, isNotNull, reason: input);
        expect(local!.isUtc, isFalse, reason: input);
        expect(
          !_sameFields(local, now!) || old == local.toUtc(),
          isTrue,
          reason: input,
        );
      }
    });
  });

  group('parseDateTime does not read the machine zone', () {
    test(
      'under TZ=UTC every input reads as the 1.28 parser read it',
      () async {
        final readings = await _readingsUnder('UTC', generated: true);
        expect(readings, isNotNull);
        expect(readings!.keys, containsAll(generatedDateInputs().toSet()));
        for (final MapEntry(key: input, value: (old, now))
            in readings.entries) {
          if (yearsPastRange.contains(input)) {
            expect(old, isNot(startsWith(input.substring(1, 7))));
            expect(now, isNull);
          } else {
            expect(now, old, reason: input);
          }
        }
      },
      testOn: '!windows',
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'under TZ=America/New_York a time the clocks skip keeps its wall '
      'clock, in every form, and nothing else changes',
      () async {
        final readings = await _readingsUnder('America/New_York');
        if (readings == null) {
          markTestSkipped('this platform does not read TZ=America/New_York');
          return;
        }
        for (final input in newYorkGapInputs) {
          expect(
            readings[input]!.$2,
            '2026-03-08T02:30:00.000Z',
            reason: input,
          );
          expect(readings[input]!.$1, '2026-03-08T03:30:00.000Z');
        }
        final changed = [
          for (final MapEntry(key: input, value: (old, now))
              in readings.entries)
            if (old != now) input,
        ];
        expect(
          changed,
          unorderedEquals([
            ...newYorkGapInputs,
            ...compactOffsetLookalikes,
            ...yearsPastRange,
          ]),
        );
        // The date the 1.28 parser took for one with an offset: it moved
        // by New York's offset (five hours in December).
        expect(readings['2024-1201'], (
          '2024-12-01T05:00:00.000Z',
          '2024-12-01T00:00:00.000Z',
        ));
      },
      testOn: '!windows',
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'under TZ=America/Sao_Paulo a day the clocks start at 01:00 still '
      'starts at midnight',
      () async {
        final readings = await _readingsUnder('America/Sao_Paulo');
        final (old, now) = readings![saoPauloGapDate]!;
        if (old != '2018-11-04T01:00:00.000Z') {
          markTestSkipped('this platform does not read TZ=America/Sao_Paulo');
          return;
        }
        expect(now, '2018-11-04T00:00:00.000Z');
      },
      testOn: '!windows',
      timeout: const Timeout(Duration(minutes: 2)),
    );
  });
}
