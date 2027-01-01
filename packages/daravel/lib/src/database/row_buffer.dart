import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'column_rows.dart';
import 'result_buffer.dart';

/// How much the last reply of a statement needed in a [RowBuffer]: as much
/// as the next one starts with.
final class RowBufferSize {
  /// The bytes of its rows.
  int bytes = 0;

  /// The places of its cells.
  int cells = 0;
}

/// The rows of a reply on their way to a [ResultBuffer]: a driver copies the
/// bytes of a row and notes where each cell lies.
final class RowBuffer {
  /// As big as what [_last] says, and tells it what was needed.
  RowBuffer(this._last)
    : bytes = Uint8List(_last.bytes),
      cells = Int32List(_last.cells);

  final RowBufferSize _last;

  /// The copied rows, and where their cells are: see [ResultBuffer.cells].
  Uint8List bytes;

  /// [bytes], for numbers: where the driver writes them itself.
  @internal
  late ByteData data = ByteData.sublistView(bytes);

  /// See [ResultBuffer.cells].
  Int32List cells;

  /// See [ResultBuffer.boxed].
  final List<Object?> boxed = <Object?>[];

  /// How many of [bytes] are used.
  int size = 0;

  /// The rows in it.
  int length = 0;

  /// Whether a row of [count] bytes still fits a [ResultBuffer].
  bool takes(int count) => size + count <= ResultBuffer.mostBytes;

  /// Makes room for a row of [columns] cells in [count] bytes; [cells].
  Int32List roomFor(int count, int columns) {
    if (size + count > bytes.length) {
      bytes = Uint8List(max(2 * bytes.length, size + count))
        ..setRange(0, size, bytes);
      data = ByteData.sublistView(bytes);
    }
    final places = 2 * (length + 1) * columns;
    if (places > cells.length) {
      cells = Int32List(max(2 * cells.length, places))
        ..setRange(0, places - 2 * columns, cells);
    }
    return cells;
  }

  /// The rows, whose columns are those of [table].
  ResultBuffer result(ColumnTable table) {
    _last
      ..bytes = size
      ..cells = 2 * length * table.names.length;
    // A model may keep it for long: not with much room to spare.
    return ResultBuffer(
      table,
      length,
      bytes.length > size + size ~/ 4 ? bytes.sublist(0, size) : bytes,
      cells,
      boxed: boxed,
    );
  }

  /// The rows as lists of values, for a reply that is too big.
  List<List<Object?>> lists(ColumnTable table) {
    final rows = result(table);
    return [for (var i = 0; i < length; i++) rows.values(i)];
  }
}
