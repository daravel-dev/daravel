import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'bindings.dart';
import 'result.dart';

/// How a column is written: made once per model and statement, then the
/// rows go to JSON without a value of Dart in between. The native writer and
/// the Dart one read the same plan and write the same bytes.
final class JsonPlan {
  JsonPlan._(this._steps);

  final Uint8List _steps;

  /// The object of each row of [columns]. The names in [dateTimes] are cast
  /// to dates; [related] is one more key with the object of the row that a
  /// link names, by [relatedPlan]. `null` when a column cannot be written
  /// from its bytes.
  static JsonPlan? of(
    ColumnTable columns, {
    int source = 0,
    Set<String> dateTimes = const {},
    String? related,
    JsonPlan? relatedPlan,
  }) {
    final out = BytesBuilder();
    void number(int v) => out.add(
      Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little),
    );
    var before = '{';
    for (var i = 0; i < columns.names.length; i++) {
      final name = columns.names[i];
      final date = dateTimes.contains(name);
      final form = switch (columns.kinds[i]) {
        CellKind.text when !date => 0,
        CellKind.digits when !date => 1,
        CellKind.int64Le when !date => 2,
        CellKind.int64Be when !date => 3,
        CellKind.int32Le when !date => 4,
        CellKind.int32Be when !date => 5,
        CellKind.dateTimeText when date => 6,
        CellKind.mysqlDateTime when date => 7,
        CellKind.timestamp when date => 8,
        _ => -1,
      };
      if (form < 0) return null;
      final key = utf8.encode('$before${jsonEncode(name)}:');
      before = ',';
      out.add([1, source, form, 0]);
      number(i);
      number(key.length);
      out.add(key);
    }
    if (related != null && relatedPlan != null) {
      final key = utf8.encode('$before${jsonEncode(related)}:');
      out.add([3, 0, 0, 0]);
      number(key.length);
      out.add(key);
      number(relatedPlan._steps.length);
      out.add(relatedPlan._steps);
    }
    out.add([2, 0, 0, 0]);
    number(1);
    out.addByte(0x7D);
    return JsonPlan._(out.takeBytes());
  }

  static Uint8List _scratch = Uint8List(1 << 16);

  /// The rows of [main] by the native writer, or `null` when it cannot.
  Uint8List? native(CoreResult main, CoreResult related, Int32List links) {
    for (;;) {
      final n = dnJson(
        _steps.address,
        _steps.length,
        main.bytes.address,
        main.bytes.length,
        main.cells.address,
        main.cells.length,
        main.columns.names.length,
        related.bytes.address,
        related.bytes.length,
        related.cells.address,
        related.cells.length,
        related.columns.names.length,
        links.address,
        links.length,
        0,
        main.length,
        _scratch.address,
        _scratch.length,
      );
      if (n >= 0) return Uint8List.sublistView(_scratch, 0, n);
      if (n == -1) return null;
      _scratch = Uint8List(-n);
    }
  }

  late final List<_Step> _read = _parse(_steps, 0, _steps.length);

  static List<_Step> _parse(Uint8List b, int at, int end) {
    final d = ByteData.sublistView(b);
    final steps = <_Step>[];
    Uint8List take(int n) =>
        Uint8List.fromList(Uint8List.sublistView(b, at, at += n));
    int number() => d.getUint32((at += 4) - 4, Endian.little);
    while (at < end) {
      final kind = b[at], source = b[at + 1], form = b[at + 2];
      at += 4;
      switch (kind) {
        case 1:
          final column = number();
          steps.add(_Step(1, source, form, column, take(number()), const []));
        case 2:
          steps.add(_Step(2, 0, 0, 0, take(number()), const []));
        default:
          final key = take(number());
          final n = number();
          steps.add(_Step(3, 0, 0, 0, key, _parse(b, at, at + n)));
          at += n;
      }
    }
    return steps;
  }

  /// The same rows written by Dart from the same bytes.
  Uint8List dart(CoreResult main, CoreResult related, Int32List links) {
    final writer = _Writer([main, related], links);
    for (var row = 0; row < main.length; row++) {
      if (row > 0) writer.byte(0x2C);
      writer.steps(_read, row);
    }
    return Uint8List.sublistView(writer.out, 0, writer.length);
  }
}

final class _Step {
  _Step(
    this.kind,
    this.source,
    this.form,
    this.column,
    this.before,
    this.inner,
  );

  final int kind;
  final int source;
  final int form;
  final int column;
  final Uint8List before;
  final List<_Step> inner;
}

final class _Writer {
  _Writer(this.sources, this.links);

  final List<CoreResult> sources;
  final Int32List links;
  static Uint8List _kept = Uint8List(1 << 16);
  Uint8List out = _kept;
  int length = 0;

  void ensure(int more) {
    if (length + more > out.length) {
      out = _kept = Uint8List((length + more) * 2)..setRange(0, length, out);
    }
  }

  void byte(int b) {
    ensure(1);
    out[length++] = b;
  }

  void steps(List<_Step> plan, int row) {
    for (final step in plan) {
      final before = step.before;
      ensure(before.length + 40);
      final o = out;
      var at = length;
      for (var i = 0; i < before.length; i++) {
        o[at++] = before[i];
      }
      length = at;
      if (step.kind == 1) {
        cell(sources[step.source], step.form, row, step.column);
      } else if (step.kind == 3) {
        final to = links[row];
        if (to < 0) {
          _null();
        } else {
          steps(step.inner, to);
        }
      }
    }
  }

  void _null() {
    ensure(4);
    out.setAll(length, const [0x6E, 0x75, 0x6C, 0x6C]);
    length += 4;
  }

  void cell(CoreResult source, int form, int row, int column) {
    final i = 2 * (row * source.columns.kinds.length + column);
    final start = source.cells[i];
    if (start < 0) return _null();
    final end = source.cells[i + 1];
    final b = source.bytes;
    switch (form) {
      case 0:
        ensure(end - start + 2);
        final o = out;
        var at = length;
        o[at++] = 0x22;
        for (var k = start; k < end; k++) {
          final c = b[k];
          if (c < 0x20 || c == 0x22 || c == 0x5C || c >= 0x80) {
            throw UnsupportedError('The lab writes plain ASCII only');
          }
          o[at++] = c;
        }
        o[at++] = 0x22;
        length = at;
      case 1:
        ensure(end - start);
        final o = out;
        var at = length;
        for (var k = start; k < end; k++) {
          o[at++] = b[k];
        }
        length = at;
      case 6:
        ensure(29);
        final o = out;
        var at = length;
        o[at++] = 0x22;
        for (var k = start; k < end; k++) {
          o[at++] = b[k];
        }
        o[at - (end - start) + 10] = 0x54;
        if (end - start == 19) o[at++] = 0x2E;
        final stop = length + 27;
        while (at < stop) {
          o[at++] = 0x30;
        }
        o[at++] = 0x5A;
        o[at++] = 0x22;
        length = at;
      default:
        _other(source, form, start, end);
    }
  }

  void _other(CoreResult source, int form, int start, int end) {
    switch (form) {
      case 7:
        final d = source.bytes;
        final n = end - start;
        if (n < 4) return _null();
        _date(
          d[start] | d[start + 1] << 8,
          d[start + 2],
          d[start + 3],
          n > 4 ? d[start + 4] * 3600 + d[start + 5] * 60 + d[start + 6] : 0,
          n > 7 ? source.value(CellKind.int32Le, start + 7, end)! as int : 0,
        );
      case 8:
        // Days since 1 March 0000 and the rest of the day.
        final us = source.value(CellKind.int64Be, start, end)! as int;
        final day = (us - us % 86400000000) ~/ 86400000000;
        final rest = us - day * 86400000000;
        final z = day + 730425;
        final era = (z - z % 146097) ~/ 146097;
        final doe = z - era * 146097;
        final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
        final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
        final mp = (5 * doy + 2) ~/ 153;
        final month = mp < 10 ? mp + 3 : mp - 9;
        final seconds = rest ~/ 1000000;
        _date(
          yoe + era * 400 + (month <= 2 ? 1 : 0),
          month,
          doy - (153 * mp + 2) ~/ 5 + 1,
          seconds,
          rest - seconds * 1000000,
        );
      default:
        _int(
          source.value(
                switch (form) {
                  2 => CellKind.int64Le,
                  3 => CellKind.int64Be,
                  4 => CellKind.int32Le,
                  _ => CellKind.int32Be,
                },
                start,
                end,
              )!
              as int,
        );
    }
  }

  void _two(int at, int v) {
    final tens = v ~/ 10;
    out[at] = 0x30 + tens;
    out[at + 1] = 0x30 + v - tens * 10;
  }

  /// `"2026-01-02T03:04:05.000000Z"`.
  void _date(int year, int month, int day, int seconds, int micros) {
    ensure(29);
    final o = out;
    final at = length;
    final hours = seconds ~/ 3600;
    final minutes = seconds ~/ 60 - hours * 60;
    o[at] = 0x22;
    _two(at + 1, year ~/ 100);
    _two(at + 3, year % 100);
    o[at + 5] = 0x2D;
    _two(at + 6, month);
    o[at + 8] = 0x2D;
    _two(at + 9, day);
    o[at + 11] = 0x54;
    _two(at + 12, hours);
    o[at + 14] = 0x3A;
    _two(at + 15, minutes);
    o[at + 17] = 0x3A;
    _two(at + 18, seconds % 60);
    o[at + 20] = 0x2E;
    _two(at + 21, micros ~/ 10000);
    _two(at + 23, micros ~/ 100 % 100);
    _two(at + 25, micros % 100);
    o[at + 27] = 0x5A;
    o[at + 28] = 0x22;
    length = at + 29;
  }

  void _int(int value) {
    ensure(20);
    if (value < 0) {
      final text = '$value';
      for (var i = 0; i < text.length; i++) {
        out[length++] = text.codeUnitAt(i);
      }
      return;
    }
    var digits = 1;
    for (var rest = value ~/ 10; rest != 0; rest ~/= 10) {
      digits++;
    }
    var at = length += digits;
    do {
      final tens = value ~/ 10;
      out[--at] = 0x30 + value - tens * 10;
      value = tens;
    } while (value != 0);
  }
}
