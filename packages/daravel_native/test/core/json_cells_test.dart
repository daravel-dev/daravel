// ignore_for_file: experimental_member_use, invalid_use_of_internal_member

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

import '../../../daravel/test/database/model_direct_json_test.dart' as direct;
import '../../../daravel/test/database/model_rows_by_position_test.dart'
    as by_position;
import '../../../daravel/test/support/wire_rows.dart';

final class Entry extends Model {
  static late ModelDefinition<Entry> definition;

  @override
  ModelDefinition<Entry> get modelDefinition => definition;
}

/// The native writer, and how many columns it wrote.
final class Counted implements JsonCells {
  final JsonCells _native = const NativeJsonCells();
  int columns = 0;

  @override
  Uint8List plan(List<JsonCell> columns) => _native.plan(columns);

  @override
  int write(
    Uint8List plan,
    Uint8List bytes,
    Int32List cells,
    int first,
    int from,
    Uint8List out,
    int at,
  ) {
    final done = _native.write(plan, bytes, cells, first, from, out, at);
    columns += done ~/ JsonCells.columnUnit - from;
    return done;
  }
}

Uint8List body(Object? value) =>
    (Response.json(value).body as BytesBody).bytes as Uint8List;

void main() {
  if (testCore() == null) {
    test('native JSON', () {}, skip: 'no library of the core');
    return;
  }
  final native = Counted();
  setUp(() => JsonCells.current = native);
  tearDown(() => JsonCells.current = null);

  // Those of Daravel's writer, which compare it with `toJson`.
  group('direct:', direct.main);
  group('by position:', by_position.main);

  test('random results: the bytes of the Dart writer', () {
    final random = Random(1);
    const names = ['id', 'text', 'an "odd" näme', 'at', 'day', 'n', 'x', 's'];
    native.columns = 0;
    for (var round = 0; round < 3000; round++) {
      final casts = [
        null, Cast.integer, Cast.string, Cast.dateTime, Cast.date, //
        Cast.boolean, Cast.decimal,
      ];
      Entry.definition = ModelDefinition<Entry>(
        table: 'entries',
        factory: Entry.new,
        casts: {
          for (final name in names) name: ?casts[random.nextInt(casts.length)],
        },
        hidden: [names[random.nextInt(names.length)]],
        accessors: {if (round % 5 == 0) 'n': (_) => 'mine'},
      );
      final rows = wireRows(random, names, 5);
      List<Entry> models() => Entry.definition.hydrateAll(rows);
      JsonCells.current = null;
      final expected = _bytesOrError(models);
      JsonCells.current = native;
      expect(_bytesOrError(models), expected, reason: 'round $round');
    }
    expect(native.columns, isPositive);
  });

  test('a usual table is written by it alone', () {
    Entry.definition = ModelDefinition<Entry>(
      table: 'entries',
      factory: Entry.new,
      casts: {'id': Cast.integer, 'created_at': Cast.dateTime},
      hidden: ['secret'],
    );
    final bytes = ByteData(20)
      ..setInt64(0, -5)
      ..setInt64(8, 1)
      ..setUint32(16, 0x61C3A922); // aé"
    final rows = ResultBuffer(
      ColumnTable(
        ['id', 'text', 'secret', 'created_at'],
        Uint8List.fromList([
          CellKind.int64Be, CellKind.text, CellKind.text, //
          CellKind.pgTimestampTz,
        ]),
      ),
      2,
      bytes.buffer.asUint8List(),
      Int32List.fromList([0, 8, 16, 20, 0, 1, 8, 16, 0, 8, -1, 0, 0, 1, -1, 0]),
    );
    native.columns = 0;
    expect(
      utf8.decode(body(Entry.definition.hydrateAll(rows))),
      r'[{"id":-5,"text":"aé\"","created_at":"2000-01-01T00:00:00.000001Z"},'
      '{"id":-5,"text":null,"created_at":null}]',
    );
    expect(native.columns, 8);
  });

  test('so is a date of MySQL, with any digits of the second', () {
    Entry.definition = ModelDefinition<Entry>(
      table: 'entries',
      factory: Entry.new,
      casts: {
        for (var n = 0; n <= 6; n++) 'at$n': Cast.dateTime,
        'day': Cast.date,
      },
    );
    final kinds = [
      for (var n = 0; n <= 6; n++) CellKind.mysqlDateTime + n,
      CellKind.mysqlDate,
    ];
    // 2024-02-29 23:05:09.5, 11 bytes, then 7, then 4 of them.
    final bytes = Uint8List.fromList([
      ...[0xe8, 0x07, 2, 29, 23, 5, 9, 0x20, 0xa1, 0x07, 0],
    ]);
    final rows = ResultBuffer(
      ColumnTable([
        for (var n = 0; n <= 6; n++) 'at$n',
        'day',
      ], Uint8List.fromList(kinds)),
      3,
      bytes,
      Int32List.fromList([
        for (final length in [11, 7, 4])
          for (final kind in kinds) ...[
            0,
            kind == CellKind.mysqlDate ? 4 : length,
          ],
      ]),
    );
    native.columns = 0;
    final written = utf8.decode(body(Entry.definition.hydrateAll(rows)));
    expect(native.columns, 3 * kinds.length);
    expect(jsonDecode(written), [
      for (final time in [
        '23:05:09.500000',
        '23:05:09.000000',
        '00:00:00.000000',
      ])
        {
          for (var n = 0; n <= 6; n++) 'at$n': '2024-02-29T${time}Z',
          'day': '2024-02-29T00:00:00.000000Z',
        },
    ]);
  });

  test('a text longer than the room there is', () {
    Entry.definition = ModelDefinition<Entry>(
      table: 'entries',
      factory: Entry.new,
    );
    final text = 'long "text" ' * 20000;
    final bytes = utf8.encode(text);
    final rows = ResultBuffer(
      ColumnTable([
        'a',
        'b',
      ], Uint8List.fromList([CellKind.text, CellKind.text])),
      1,
      bytes,
      Int32List.fromList([0, bytes.length, 0, 4]),
    );
    expect(jsonDecode(utf8.decode(body(Entry.definition.hydrateAll(rows)))), [
      {'a': text, 'b': 'long'},
    ]);
  });
}

/// A value that no cast reads (text in a date) fails either way.
Object _bytesOrError(List<Entry> Function() models) {
  try {
    return utf8.decode(body(models()));
  } on Object catch (error) {
    return error.runtimeType;
  }
}
