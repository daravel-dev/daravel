// Daravel's own test of the vendored client (not from mysql_dart): the
// text the binary protocol's DATE, DATETIME, TIMESTAMP and TIME values are
// read as, against the formatter mysql_dart 4.0.1 shipped (#750).

import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_mysql/src/wire/mysql_protocol.dart';
import 'package:test/test.dart';

void main() {
  group('binary DATE, DATETIME and TIMESTAMP', () {
    test('known values', () {
      expect(_dateTime(4, 2024, 3, 9), ('2024-03-09 00:00:00', 5));
      expect(_dateTime(4, 999, 1, 5), ('0999-01-05 00:00:00', 5));
      expect(_dateTime(7, 0, 0, 0, 0, 0, 0), ('0000-00-00 00:00:00', 8));
      expect(_dateTime(11, 9999, 12, 31, 23, 59, 59, 999999), (
        '9999-12-31 23:59:59.999999',
        12,
      ));
      expect(_dateTime(11, 2024, 3, 9, 1, 2, 3, 5000), (
        '2024-03-09 01:02:03.005000',
        12,
      ));
      expect(_dateTime(11, 65535, 255, 100, 255, 99, 100, 4294967295), (
        '65535-255-100 255:99:100.4294967295',
        12,
      ));
      expect(_read(mysqlColumnTypeDateTime, [0]), ('0000-00-00 00:00:00', 1));
    });

    test('the same text as mysql_dart 4.0.1 for edge values', () {
      const years = [0, 1, 9, 10, 99, 999, 1000, 2024, 9999, 10000, 65535];
      const twoDigit = [0, 1, 9, 10, 59, 99, 100, 255];
      const micros = [0, 1, 5000, 500000, 999999, 1000000, 4294967295];
      var checked = 0;
      for (final type in _dateTypes) {
        for (final year in years) {
          for (final month in twoDigit) {
            for (final day in twoDigit) {
              _expectSameDateTime(type, [4, ..._le(year, 2), month, day]);
              checked++;
            }
          }
          for (final hour in twoDigit) {
            for (final minute in twoDigit) {
              for (final second in twoDigit) {
                final dateTime = [7, ..._le(year, 2), 12, 31];
                _expectSameDateTime(type, [...dateTime, hour, minute, second]);
                for (final micro in micros) {
                  _expectSameDateTime(type, [
                    11,
                    ..._le(year, 2),
                    12,
                    31,
                    hour,
                    minute,
                    second,
                    ..._le(micro, 4),
                  ]);
                }
                checked += 1 + micros.length;
              }
            }
          }
        }
        _expectSameDateTime(type, [0]);
      }
      expect(checked, greaterThan(50000));
    });

    test('the same text as mysql_dart 4.0.1 for random values', () {
      final random = Random(750);
      for (var i = 0; i < 6000; i++) {
        final length = const [0, 4, 7, 11][random.nextInt(4)];
        final wide = random.nextInt(4) == 0;
        final payload = <int>[
          length,
          if (length >= 4) ...[
            ..._le(random.nextInt(wide ? 65536 : 10000), 2),
            random.nextInt(wide ? 256 : 13),
            random.nextInt(wide ? 256 : 32),
          ],
          if (length >= 7) ...[
            random.nextInt(wide ? 256 : 24),
            random.nextInt(wide ? 256 : 60),
            random.nextInt(wide ? 256 : 60),
          ],
          if (length == 11)
            ..._le(wide ? random.nextInt(1 << 32) : random.nextInt(1000000), 4),
        ];
        _expectSameDateTime(
          _dateTypes[random.nextInt(_dateTypes.length)],
          payload,
          prefix: random.nextInt(8),
        );
      }
    });
  });

  group('binary TIME', () {
    test('known values', () {
      expect(_time(8, false, 0, 1, 2, 3), ('01:02:03', 9));
      expect(_time(8, true, 34, 22, 59, 59), ('-838:59:59', 9));
      expect(_time(12, true, 0, 0, 0, 1, 5000), ('-00:00:01.005000', 13));
      expect(_time(12, false, 4294967295, 255, 255, 255, 4294967295), (
        '103079215335:255:255.4294967295',
        13,
      ));
      expect(_read(mysqlColumnTypeTime, [0]), ('00:00:00', 1));
    });

    test('the same text as mysql_dart 4.0.1 for edge values', () {
      const signs = [0, 1, 255];
      const days = [0, 1, 4, 34, 100, 4294967295];
      const units = [0, 1, 9, 10, 23, 59, 99, 100, 255];
      const micros = [0, 1, 5000, 999999, 1000000, 4294967295];
      for (final type in _timeTypes) {
        for (final sign in signs) {
          for (final day in days) {
            for (final hour in units) {
              for (final minute in units) {
                for (final second in units) {
                  final time = [sign, ..._le(day, 4), hour, minute, second];
                  _expectSameTime(type, [8, ...time]);
                  for (final micro in micros) {
                    _expectSameTime(type, [12, ...time, ..._le(micro, 4)]);
                  }
                }
              }
            }
          }
        }
        _expectSameTime(type, [0]);
      }
    });

    test('the same text as mysql_dart 4.0.1 for random values', () {
      final random = Random(7500);
      for (var i = 0; i < 6000; i++) {
        final length = const [0, 8, 12][random.nextInt(3)];
        final wide = random.nextInt(4) == 0;
        final payload = <int>[
          length,
          if (length >= 8) ...[
            random.nextInt(wide ? 256 : 2),
            ..._le(wide ? random.nextInt(1 << 32) : random.nextInt(35), 4),
            random.nextInt(wide ? 256 : 24),
            random.nextInt(wide ? 256 : 60),
            random.nextInt(wide ? 256 : 60),
          ],
          if (length == 12)
            ..._le(wide ? random.nextInt(1 << 32) : random.nextInt(1000000), 4),
        ];
        _expectSameTime(
          _timeTypes[random.nextInt(_timeTypes.length)],
          payload,
          prefix: random.nextInt(8),
        );
      }
    });
  });
}

const _dateTypes = [
  mysqlColumnTypeDate,
  mysqlColumnTypeDateTime,
  mysqlColumnTypeTimestamp,
];

const _timeTypes = [mysqlColumnTypeTime, mysqlColumnTypeTime2];

/// [value] as [width] little-endian bytes.
List<int> _le(int value, int width) => [
  for (var i = 0; i < width; i++) (value >> (8 * i)) & 0xff,
];

(Object?, int) _dateTime(
  int length,
  int year,
  int month,
  int day, [
  int hour = 0,
  int minute = 0,
  int second = 0,
  int micro = 0,
]) => _read(mysqlColumnTypeDateTime, [
  length,
  ..._le(year, 2),
  month,
  day,
  if (length >= 7) ...[hour, minute, second],
  if (length == 11) ..._le(micro, 4),
]);

(Object?, int) _time(
  int length,
  bool negative,
  int days,
  int hour,
  int minute,
  int second, [
  int micro = 0,
]) => _read(mysqlColumnTypeTime, [
  length,
  if (negative) 1 else 0,
  ..._le(days, 4),
  hour,
  minute,
  second,
  if (length == 12) ..._le(micro, 4),
]);

/// Reads [payload] as a binary value of [type] after [prefix] other bytes,
/// with three bytes after it, as in a row.
(Object?, int) _read(int type, List<int> payload, {int prefix = 0}) {
  final bytes = Uint8List.fromList([
    for (var i = 0; i < prefix; i++) 0xa5,
    ...payload,
    0x5a,
    0x5a,
    0x5a,
  ]);
  return parseBinaryColumnData(
    type,
    ByteData.sublistView(bytes),
    bytes,
    prefix,
  );
}

void _expectSameDateTime(int type, List<int> payload, {int prefix = 0}) {
  final data = ByteData.sublistView(Uint8List.fromList(payload));
  expect(
    _read(type, payload, prefix: prefix),
    _referenceDateTime(data),
    reason: 'type $type, bytes $payload',
  );
}

void _expectSameTime(int type, List<int> payload, {int prefix = 0}) {
  final data = ByteData.sublistView(Uint8List.fromList(payload));
  expect(
    _read(type, payload, prefix: prefix),
    _referenceTime(data),
    reason: 'type $type, bytes $payload',
  );
}

// The two functions below are _parseBinaryDateTime and _parseBinaryTime of
// mysql_dart 4.0.1 (lib/src/mysql_protocol/mysql_column_type.dart; MIT,
// Copyright (c) 2022-2025 Isaque Neves, and BSD, Copyright 2022 Georgiy
// Uvarov: see packages/daravel_mysql/THIRD_PARTY_NOTICES.md), as vendored
// before #750, without the length checks, reading from offset 0.

(String, int) _referenceDateTime(ByteData data) {
  final numOfBytes = data.getUint8(0);
  if (numOfBytes == 0) {
    return ('0000-00-00 00:00:00', 1);
  }

  var offset = 1;
  final year = data.getUint16(offset, Endian.little);
  final month = data.getUint8(offset + 2);
  final day = data.getUint8(offset + 3);
  offset += 4;

  var hour = 0, minute = 0, second = 0, microSecond = 0;
  if (numOfBytes >= 7) {
    hour = data.getUint8(offset);
    minute = data.getUint8(offset + 1);
    second = data.getUint8(offset + 2);
    offset += 3;
  }
  if (numOfBytes == 11) {
    microSecond = data.getUint32(offset, Endian.little);
  }

  final result = StringBuffer()
    ..write('${year.toString().padLeft(4, '0')}-')
    ..write('${month.toString().padLeft(2, '0')}-')
    ..write('${day.toString().padLeft(2, '0')} ')
    ..write('${hour.toString().padLeft(2, '0')}:')
    ..write('${minute.toString().padLeft(2, '0')}:')
    ..write(second.toString().padLeft(2, '0'));

  if (numOfBytes == 11) {
    result.write('.${microSecond.toString().padLeft(6, '0')}');
  }

  return (result.toString(), 1 + numOfBytes);
}

(String, int) _referenceTime(ByteData data) {
  final numOfBytes = data.getUint8(0);
  if (numOfBytes == 0) {
    return ('00:00:00', 1);
  }

  const offset = 1;
  final isNegative = data.getUint8(offset) > 0;
  final days = data.getUint32(offset + 1, Endian.little);
  final hours = data.getUint8(offset + 5) + days * 24;
  final minutes = data.getUint8(offset + 6);
  final seconds = data.getUint8(offset + 7);

  final timeResult = StringBuffer();
  if (isNegative) {
    timeResult.write('-');
  }
  timeResult.write('${hours.toString().padLeft(2, '0')}:');
  timeResult.write('${minutes.toString().padLeft(2, '0')}:');
  timeResult.write(seconds.toString().padLeft(2, '0'));

  if (numOfBytes == 12) {
    final microSecond = data.getUint32(offset + 8, Endian.little);
    timeResult.write('.${microSecond.toString().padLeft(6, '0')}');
  }

  return (timeResult.toString(), 1 + numOfBytes);
}
