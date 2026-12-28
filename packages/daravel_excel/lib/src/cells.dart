/// Column letters, Excel dates and number formats.
library;

import 'dart:async';

import 'package:daravel/daravel.dart';

/// `0` → `A`, `25` → `Z`, `26` → `AA` (zero-based index to letters).
String columnLetter(int index) {
  var n = index + 1;
  final letters = StringBuffer();
  final out = <int>[];
  while (n > 0) {
    final r = (n - 1) % 26;
    out.add(0x41 + r);
    n = (n - 1) ~/ 26;
  }
  for (final c in out.reversed) {
    letters.writeCharCode(c);
  }
  return letters.toString();
}

/// The number of columns a worksheet holds (`A` to `XFD`), the limit of
/// the file format (ECMA-376, and Excel's).
const int maxColumns = 16384;

/// PhpSpreadsheet's longest cell text; longer text is cut, as it does.
const int maxCellLength = 32767;

/// [text], or its first [length] UTF-16 units; one less where that would
/// leave half of a character such as an emoji.
String cutText(String text, int length) => text.length <= length
    ? text
    : text.substring(
        0,
        text.codeUnitAt(length - 1) & 0xFC00 == 0xD800 ? length - 1 : length,
      );

/// `A` → `0`, `AA` → `26` (letters to zero-based index), ignoring case.
///
/// A column past `XFD` (index 16 383) is a [FormatException]: no workbook
/// holds one, and a reader that took `ZZZZZZ1` at its word filled a row
/// with hundreds of millions of empty cells before the first value.
int columnIndex(String letters) {
  if (letters.isEmpty) {
    // It used to answer -1.
    throw const FormatException('Not a column: no letters');
  }
  var n = 0;
  for (final unit in letters.toUpperCase().codeUnits) {
    if (unit < 0x41 || unit > 0x5A) {
      throw FormatException('Not a column: ${_quoted(letters)}');
    }
    n = n * 26 + (unit - 0x40);
    if (n > maxColumns) {
      throw FormatException(
        'Column ${_quoted(letters)} is past XFD, the last of the $maxColumns '
        'columns a worksheet holds.',
      );
    }
  }
  return n - 1;
}

/// [letters] for a message, at most 16 characters: a reference of a
/// megabyte of letters must not become a megabyte of log line.
String _quoted(String letters) =>
    letters.length <= 16 ? letters : '${letters.substring(0, 16)}…';

/// The date system of the file that an import reads, for the [ExcelDate] of
/// what runs in it (PhpSpreadsheet's `Date::setExcelCalendar`). A value of the
/// zone, since an isolate runs many imports at once.
///
/// It holds in the container's scope that the import runs in only: a job that
/// the import dispatches to the sync queue runs in its zone, but has a scope of
/// its own, and the dates that it would have in a worker.
final class DateSystem {
  static final Object _read = Object();
  static final Object _written = Object();

  final Object? _scope = Container.currentOrNull?.currentScope;

  /// Whether the file counts its days from 1904, once it is open.
  bool date1904 = false;

  /// Runs [body], an import, with the dates of this system.
  R run<R>(R Function() body) =>
      runZoned(body, zoneValues: {_read: this, _written: this});

  /// Runs [body], an export: it writes the 1900 system, and what it reads is
  /// still of the import that it may run in.
  static R runExport<R>(R Function() body) =>
      runZoned(body, zoneValues: {_written: null});

  static bool _uses1904(Object key) => switch (Zone.current[key]) {
    final DateSystem system =>
      system.date1904 &&
          identical(system._scope, Container.currentOrNull?.currentScope),
    _ => false,
  };
}

/// Excel's serial dates (the 1900 system, with its phantom 29 February
/// 1900, or the 1904 system): what a date cell holds.
///
/// Within an import, both ways use the date system of the workbook that is
/// imported, unless `date1904` says which; elsewhere, also in a job that the
/// import dispatches or in another `Container.runScoped` that it opens, the
/// 1900 system. An export writes the 1900 system, also within an import: pass
/// `date1904: false` for a serial that is made in an import and exported as a
/// number.
abstract final class ExcelDate {
  static final DateTime _epoch = DateTime.utc(1899, 12, 30);

  static final DateTime _epoch1904 = DateTime.utc(1904);

  /// [value] as an Excel serial number (days since 1899-12-30, the time
  /// as a fraction), read in UTC; with [date1904], days since 1904-01-01
  /// (a workbook whose reader says `date1904`).
  static double fromDateTime(DateTime value, {bool? date1904}) {
    final utc = value.isUtc
        ? value
        : DateTime.utc(
            value.year,
            value.month,
            value.day,
            value.hour,
            value.minute,
            value.second,
            value.millisecond,
            value.microsecond,
          );
    if (date1904 ?? DateSystem._uses1904(DateSystem._written)) {
      return utc.difference(_epoch1904).inMicroseconds /
          Duration.microsecondsPerDay;
    }
    var days =
        utc.difference(_epoch).inMicroseconds / Duration.microsecondsPerDay;
    // Serial 60 is 1900-02-29, which never existed: dates before March
    // 1900 are one lower.
    if (days < 61) {
      days -= 1;
    }
    return days;
  }

  /// The date of the serial [value] (`Date::excelToDateTimeObject`), in
  /// UTC; with [date1904], a serial of a workbook that counts from
  /// 1904-01-01 (its reader's `date1904`).
  static DateTime toDateTime(num value, {bool? date1904}) {
    if (date1904 ?? DateSystem._uses1904(DateSystem._read)) {
      final micros = (value * Duration.microsecondsPerDay).round();
      return _epoch1904.add(Duration(microseconds: micros));
    }
    var days = value.toDouble();
    if (days < 60) {
      days += 1;
    }
    final micros = (days * Duration.microsecondsPerDay).round();
    return _epoch.add(Duration(microseconds: micros));
  }
}

/// Number format codes (PhpSpreadsheet's `NumberFormat` constants), for
/// `WithColumnFormatting`.
abstract final class NumberFormat {
  /// Excel's General format.
  static const String general = 'General';

  /// Text: the value as written.
  static const String text = '@';

  /// A whole number.
  static const String number = '0';

  /// A number with two decimals.
  static const String number00 = '0.00';

  /// A number with thousands separators and two decimals.
  static const String numberCommaSeparated1 = '#,##0.00';

  /// As [numberCommaSeparated1], with room for a minus sign.
  static const String numberCommaSeparated2 = '#,##0.00_-';

  /// A whole percentage.
  static const String percentage = '0%';

  /// A percentage with two decimals.
  static const String percentage00 = '0.00%';

  /// A date as `yyyy-mm-dd`.
  static const String dateYyyymmdd = 'yyyy-mm-dd';

  /// A date as `dd/mm/yyyy`.
  static const String dateDdmmyyyy = 'dd/mm/yyyy';

  /// A date and time.
  static const String dateDatetime = 'yyyy-mm-dd hh:mm:ss';

  /// A time of day.
  static const String dateTime3 = 'h:mm:ss';

  /// US dollars.
  static const String currencyUsd = r'[$$-409]#,##0.00';

  /// Euros.
  static const String currencyEur = r'[$€-2]\ #,##0.00';

  /// Indonesian rupiah, without decimals.
  static const String currencyIdr = r'[$Rp-421]\ #,##0';
}
