/// The table of date strings that `parse_date_time_test.dart` reads with
/// [parseDateTime] and with [oldParseDateTime], the parser of 1.28, kept
/// here as it was. Run as a script it prints, for every input, the two
/// readings as a JSON line, so the test can compare them in a process with
/// another `TZ`.
library;

import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';

/// `parseDateTime` of Daravel 1.28 for a string: [DateTime.tryParse],
/// which builds a local `DateTime` for text without a zone, whose fields
/// were then copied into a UTC one.
DateTime? oldParseDateTime(String raw) {
  final text = raw.trim();
  if (text.isEmpty) {
    return null;
  }
  final parsed = DateTime.tryParse(text);
  if (parsed == null) {
    return null;
  }
  final hasZone =
      text.endsWith('Z') || RegExp(r'[+-]\d\d:?\d\d$').hasMatch(text);
  return hasZone
      ? parsed.toUtc()
      : DateTime.utc(
          parsed.year,
          parsed.month,
          parsed.day,
          parsed.hour,
          parsed.minute,
          parsed.second,
          parsed.millisecond,
          parsed.microsecond,
        );
}

/// Every form `DateTime.tryParse` accepts, the forms it refuses, and the
/// edges of each.
const List<String> dateInputs = [
  // The forms databases and Model.toJson write.
  '2024-01-03',
  '2024-01-03 17:15:24',
  '2024-01-03T17:15:24',
  '2024-01-03T17:15:24Z',
  '2024-01-03T17:15:24.000000Z',
  '2024-01-03 17:15:24.5',
  '2024-01-03 17:15:24.12',
  '2024-01-03 17:15:24.123',
  '2024-01-03 17:15:24.1234',
  '2024-01-03 17:15:24.12345',
  '2024-01-03 17:15:24.123456',
  '2024-01-03 17:15:24.1234567',
  '2024-01-03 17:15:24.12345678',
  '2024-01-03 17:15:24.123456789',
  '2024-01-03 17:15:24.999999999',
  '2024-01-03 17:15:24.1234567891',
  '2024-01-03 17:15:24.000000000000001',
  '2024-01-03T17:15:24.123456789Z',
  '2024-01-03 17:15:24Z',
  '0000-01-01 00:00:00',
  '0001-01-01',
  '9999-12-31 23:59:59.999999',
  '1970-01-01 00:00:00',
  '1969-12-31 23:59:59.999999',
  '2024-02-29',
  '2023-02-28 12:00:00',
  '2000-02-29',
  '1900-02-28',
  '2024-12-31T23:59:59',
  // Values out of range: DateTime.parse carries them over.
  '2024-02-30',
  '2023-02-29',
  '1900-02-29',
  '2024-04-31 10:00:00',
  '2024-13-01',
  '2024-00-10',
  '2024-01-00',
  '2024-01-42',
  '2024-99-99 99:99:99',
  '2024-01-01 24:00:00',
  '2024-01-01 23:60:00',
  '2024-01-01 23:59:60',
  '2024-01-01 23:59:60.5',
  '2024-01-31 47:00:00Z',
  // Offsets.
  '2024-01-03T17:15:24+07:00',
  '2024-01-03T17:15:24+0700',
  '2024-01-03T17:15:24+07',
  '2024-01-03T17:15:24-05:30',
  '2024-01-03 17:15:24-0530',
  '2024-01-03 17:15:24 +07:00',
  '2024-01-03 17:15:24 Z',
  '2024-01-03 17:15:24z',
  '2024-01-03T17:15:24.123456+00:00',
  '2024-01-03T17:15:24.123456789-12:00',
  '2024-01-03T17:15:24+14:00',
  '2024-01-03T17:15:24+99:99',
  '2024-01-03T17:15+02:00',
  '2024-01-03T17+02:00',
  '2024-01-03T17Z',
  // Shorter times, compact forms, a comma.
  '2024-01-03 17',
  '2024-01-03T17',
  '2024-01-03 17:15',
  '2024-01-03T1715',
  '2024-01-03T171524',
  '20240103',
  '20240103T171524',
  '20240103 17:15:24',
  '20240103T171524.5Z',
  '202401-03',
  '2024-01-03 17:15:24,5',
  '2024-01-03 17:15:24,123456789Z',
  // Signs and years of five and six digits.
  '+2024-01-03',
  '-0001-01-01',
  '-0001-01-01 12:00:00',
  '+12024-01-03 17:15:24',
  '+002024-01-03T17:15:24Z',
  '123456-01-01',
  '275759-01-01',
  '+275760-01-01',
  '+275760-09-13T00:00:00Z',
  '+275760-09-13T00:00:00.000001Z',
  '+275760-09-12T23:59:59Z',
  '+275761-01-01T00:00:00Z',
  '+275762-01-01',
  '+290000-01-01 12:00:00',
  '-271821-04-20T00:00:00Z',
  '-271821-04-19T23:59:59.999999Z',
  '-271821-12-31',
  '-271900-01-01',
  '-290000-01-01',
  // White space.
  ' 2024-01-03 17:15:24',
  '2024-01-03 17:15:24 ',
  '\t2024-01-03\n',
  ' 2024-01-03T17:15:24Z ',
  // Not dates.
  '',
  ' ',
  'now',
  'today',
  '2024',
  '2024-01',
  '2024-1-3',
  '2024-01-3',
  '24-01-03',
  '2024/01/03',
  '2024-01-03T',
  '2024-01-03 ',
  '2024-01-03  17:15:24',
  '2024-01-03t17:15:24',
  '2024-01-03X17:15:24',
  '2024-01-03 17:1',
  '2024-01-03 17:15:2',
  '2024-01-03 17:15:24.',
  '2024-01-03 17:15:24.Z',
  '2024-01-03 17:15:24Zjunk',
  '2024-01-03 17:15:24ZZ',
  '2024-01-03 17:15:24+',
  '2024-01-03 17:15:24+7',
  '2024-01-03 17:15:24+07:0',
  '2024-01-03 17:15:24.12a',
  '2024-01-03Z',
  '2024-01-03+07:00',
  '2024-01-0a',
  '2024-0a-03',
  '20a4-01-03',
  '2024_01_03 17:15:24',
  '2024-01-03 17-15-24',
  '2024-01-03 17:15:24 junk',
  '1234567-01-01',
  '++2024-01-03',
  '٢٠٢٤-٠١-٠٣',
  '2024-01-03 17:15:24.1٢',
];

/// Wall-clock times that `TZ=America/New_York` skips (2026-03-08, 02:00 to
/// 03:00), in every form the parser reads. The 1.28 parser moved each to
/// 03:30 UTC, and still does under that `TZ`.
const List<String> newYorkGapInputs = [
  '2026-03-08 02:30:00',
  '2026-03-08T02:30:00',
  '2026-03-08 02:30:00.000000',
  '2026-03-08T02:30:00.000000000',
  ' 2026-03-08 02:30:00 ',
  '2026-03-08 02:30',
  '2026-03-08 02:30:00,0',
  '20260308T023000',
  '+002026-03-08T02:30:00',
  '2026-03-07 26:30:00',
  '2026-03-08 01:90:00',
];

/// A date written `yyyy-MMdd`: its last five characters looked like an
/// offset to the 1.28 parser, which then converted the local `DateTime` to
/// UTC. Under a `TZ` other than UTC it moved by the zone's offset.
const List<String> compactOffsetLookalikes = [
  '2024-0103',
  '2024-1201',
  '+2024-1201',
];

/// Years past the range of `DateTime` whose microseconds overflow: the
/// 1.28 parser gave a `DateTime` of another year for them (the SDK's own
/// arithmetic wraps round); now they are null.
const List<String> yearsPastRange = ['+999999-01-01', '-999999-01-01'];

/// A day that `TZ=America/Sao_Paulo` starts at 01:00: the clocks went
/// from 00:00 to 01:00 on 2018-11-04. The 1.28 parser read it as 01:00 UTC
/// under that `TZ`.
const String saoPauloGapDate = '2018-11-04';

/// [count] strings of every form above and their mistakes, the same on
/// every run: dates with and without dashes, signs and long years, fields
/// in and out of range, times of one to three fields, fractions of one to
/// twelve digits, every kind of zone, white space, and a character changed
/// now and then.
List<String> generatedDateInputs([int count = 20000]) {
  final random = Random(748);
  String two(int max) => '${random.nextInt(max)}'.padLeft(2, '0');
  T pick<T>(List<T> options) => options[random.nextInt(options.length)];
  String digits(int n) =>
      [for (var i = 0; i < n; i++) random.nextInt(10)].join();
  return [
    for (var i = 0; i < count; i++)
      () {
        final dash = random.nextInt(8) > 0 ? '-' : '';
        final year = switch (random.nextInt(20)) {
          0 => '+0${random.nextInt(27500)}'.padLeft(6, '0'),
          1 => '-${digits(4)}',
          2 => '+${digits(4)}',
          _ => '${1900 + random.nextInt(200)}',
        };
        final date = random.nextInt(10) > 0
            ? '$year$dash${two(13).replaceFirst('00', '01')}$dash'
                  '${two(29).replaceFirst('00', '01')}'
            : '$year$dash${two(100)}$dash${two(100)}';
        final colon = random.nextInt(8) > 0 ? ':' : '';
        final time = switch (random.nextInt(10)) {
          0 => '',
          1 => '${pick([' ', 'T'])}${two(30)}',
          2 => '${pick([' ', 'T'])}${two(24)}$colon${two(70)}',
          _ =>
            '${pick([' ', 'T', 'T', 't'])}${two(24)}$colon${two(60)}'
                '$colon${random.nextInt(10) > 0 ? two(60) : two(100)}'
                '${random.nextBool() ? '' : '${pick(['.', '.', ',', ''])}${digits(random.nextInt(13))}'}',
        };
        final zone = time.isEmpty || random.nextBool()
            ? ''
            : pick([
                'Z',
                'z',
                ' Z',
                '+${two(15)}:${two(60)}',
                '-${two(15)}${two(60)}',
                '+${two(100)}',
                ' -${two(24)}:${two(100)}',
              ]);
        var text = '$date$time$zone';
        if (random.nextInt(10) == 0) {
          final at = random.nextInt(text.length);
          text =
              '${text.substring(0, at)}${pick(['0', '9', '-', ':', ' ', 'T', 'Z', '.', 'x', ''])}'
              '${text.substring(at + 1)}';
        }
        if (random.nextInt(20) == 0) {
          text = ' $text\t';
        }
        return text;
      }(),
  ];
}

/// Prints `[input, 1.28 reading, current reading]` per line, as JSON.
void main(List<String> arguments) {
  for (final input in [
    if (arguments.contains('--generated')) ...generatedDateInputs(),
    ...dateInputs,
    ...newYorkGapInputs,
    ...compactOffsetLookalikes,
    ...yearsPastRange,
    saoPauloGapDate,
  ]) {
    print(
      jsonEncode([
        input,
        oldParseDateTime(input)?.toIso8601String(),
        parseDateTime(input)?.toIso8601String(),
      ]),
    );
  }
}
