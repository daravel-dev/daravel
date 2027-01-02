import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:daravel/src/database/postgres/pg_writer.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

/// The messages as the protocol describes them, put together the plain way.
final class _Plain {
  final BytesBuilder out = BytesBuilder();

  void message(String type, List<List<int>> parts) {
    final body = [for (final part in parts) ...part];
    out
      ..add(ascii.encode(type))
      ..add(int32(body.length + 4))
      ..add(body);
  }

  static List<int> int32(int value) =>
      (ByteData(4)..setInt32(0, value)).buffer.asUint8List();
  static List<int> int16(int value) =>
      (ByteData(2)..setUint16(0, value)).buffer.asUint8List();
  static List<int> text(String value) => [...utf8.encode(value), 0];

  void parse(String name, String sql, [List<int> types = const []]) =>
      message('P', [
        text(name),
        text(sql),
        int16(types.length),
        for (final type in types) int32(type),
      ]);

  /// [values]: null, a text, or bytes that are sent in binary.
  void bind(String name, List<Object?> values) => message('B', [
    [0],
    text(name),
    int16(values.length),
    for (final value in values) int16(value is Uint8List ? 1 : 0),
    int16(values.length),
    for (final value in values)
      if (value == null)
        int32(-1)
      else if (value is Uint8List) ...[
        int32(value.length),
        value,
      ] else ...[
        int32(utf8.encode('$value').length),
        utf8.encode('$value'),
      ],
    int16(1),
    int16(1),
  ]);

  void close(String kind, String name) =>
      message('C', [ascii.encode(kind), text(name)]);
  void describe(String kind, String name) =>
      message('D', [ascii.encode(kind), text(name)]);
  void execute() => message('E', [text(''), int32(0)]);
  void sync() => message('S', const []);
}

/// Where the two are not the same; -1 when they are.
int _differ(Uint8List a, Uint8List b) {
  for (var i = 0; i < max(a.length, b.length); i++) {
    if (i >= a.length || i >= b.length || a[i] != b[i]) {
      return i;
    }
  }
  return -1;
}

void main() {
  test('a statement goes out as the protocol has it, in a list of its own', () {
    final random = Random(38);
    final writer = PgWriter();
    for (var round = 0; round < 100; round++) {
      // Now and then more than the buffer holds.
      final long = round % 50 == 49 ? 70000 : 40;
      final values = List<Object?>.generate(random.nextInt(9), (_) {
        return switch (random.nextInt(5)) {
          0 => null,
          1 => random.nextInt(1 << 32) - (1 << 31),
          2 => 'a' * random.nextInt(long),
          3 => 'é€😀' * random.nextInt(long),
          _ => pg.TypedValue(
            pg.Type.byteArray,
            Uint8List.fromList(List.filled(random.nextInt(300), 0xf0)),
          ),
        };
      });
      final sent = [
        for (final value in values)
          value is pg.TypedValue ? value.value! as Uint8List : value,
      ];
      final types = [
        for (final value in values) value is pg.TypedValue ? 17 : 0,
      ];
      final sql = 'select ${'x' * random.nextInt(300)}';
      final statement = PgStatement(sql);
      final plain = _Plain();
      writer.clear();
      if (random.nextBool()) {
        writer.closeStatement(statement.name);
        plain.close('S', statement.name);
      }
      if (random.nextBool()) {
        writer.closePortal();
        plain.close('P', '');
      }
      writer
        ..parse(statement.name, statement.text, values)
        ..describeStatement(statement.nameText)
        ..bind(statement.nameText, values);
      plain
        ..parse(
          statement.name,
          sql,
          types.any((type) => type != 0) ? types : [],
        )
        ..describe('S', statement.name)
        ..bind(statement.name, sent);
      if (random.nextBool()) {
        writer.execute();
        plain
          ..execute()
          ..close('P', '');
      }
      writer.describeExecuteAndSync();
      plain
        ..describe('P', '')
        ..execute()
        ..close('P', '')
        ..sync();
      final written = writer.written;
      expect(
        _differ(written, plain.out.takeBytes()),
        -1,
        reason: 'round $round',
      );
      // `dart:io` copies one that is a view.
      expect(written.buffer.lengthInBytes, written.length);
      final kept = Uint8List.fromList(written);
      writer
        ..clear()
        ..executeAndSync();
      expect(
        _differ(written, kept),
        -1,
        reason: 'the next one leaves it alone',
      );
    }
  });

  test('as many values as one statement can have', () {
    final writer = PgWriter();
    final values = List<Object?>.generate(PgWriter.maxParameters, (i) => i);
    writer.bind(Uint8List(1), PgWriter.parametersOf(values));
    final plain = _Plain()..bind('', values);
    expect(_differ(writer.written, plain.out.takeBytes()), -1);
  });
}
