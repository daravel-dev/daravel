// ignore_for_file: experimental_member_use

import 'dart:ffi';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show JsonCell, JsonCellForm, JsonCells;
// Of package:daravel/database_driver.dart once that is on this branch.
// ignore: implementation_imports
import 'package:daravel/src/database/result_buffer.dart' show CellKind;

import 'bindings.dart';

/// [JsonCells] of `native/src/json.rs`.
final class NativeJsonCells implements JsonCells {
  const NativeJsonCells();

  @override
  Uint8List plan(List<JsonCell> columns) {
    final out = BytesBuilder(copy: false);
    for (final (:cellKind, :form, :key) in columns) {
      final isLong = key.length > 0xFFFF;
      out
        ..addByte(
          isLong && form != JsonCellForm.hidden ? _dart : _form(form, cellKind),
        )
        ..addByte(0)
        ..addByte(isLong ? 0 : key.length & 0xFF)
        ..addByte(isLong ? 0 : key.length >> 8);
      if (!isLong) out.add(key);
    }
    return out.takeBytes();
  }

  // `forms` of json.rs.
  static const int _hidden = 0, _dart = 1, _text = 2;

  static int _form(JsonCellForm form, int kind) => switch (form) {
    .hidden => _hidden,
    .other => _dart,
    .plain when kind == CellKind.text => _text,
    .string when kind == CellKind.text => _text,
    .plain || .integer => _number(kind),
    .string => _dart,
    .dateTime => switch (kind) {
      CellKind.text => 14,
      CellKind.pgTimestamp || CellKind.pgTimestampTz => 16,
      >= CellKind.mysqlDateTime => 17,
      _ => _day(kind),
    },
    .date => _day(kind),
  };

  static int _day(int kind) => switch (kind) {
    CellKind.pgDate => 15,
    CellKind.mysqlDate => 17,
    _ => _dart,
  };

  static int _number(int kind) => switch (kind) {
    CellKind.digits => 3,
    CellKind.int8 => 4,
    CellKind.uint8 => 5,
    CellKind.int16Be => 6,
    CellKind.int16Le => 7,
    CellKind.uint16Le => 8,
    CellKind.int32Be => 9,
    CellKind.int32Le => 10,
    CellKind.uint32Le => 11,
    CellKind.int64Be => 12,
    CellKind.int64Le => 13,
    _ => _dart,
  };

  @override
  int write(
    Uint8List plan,
    Uint8List bytes,
    Int32List cells,
    int first,
    int from,
    Uint8List out,
    int at,
  ) => dnJson(
    plan.address,
    plan.length,
    bytes.address,
    bytes.length,
    cells.address,
    cells.length,
    first,
    from,
    out.address,
    out.length,
    at,
  );
}
