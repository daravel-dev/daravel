import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Writes the plain columns of a row as JSON straight from the bytes the
/// database sent, in place of the writer of Daravel: a native engine gives
/// one (`package:daravel_native`). What it writes is the same.
///
/// Experimental (#762), as the native engine is.
@experimental
abstract interface class JsonCells {
  /// The one of this isolate; null, the default, for Daravel's own.
  static JsonCells? current;

  /// The columns of a result as [write] wants them: for each its `CellKind`,
  /// how it is written, and the bytes before its value (`,"name":`).
  Uint8List plan(List<JsonCell> columns);

  /// Writes the columns of a row behind the first [at] bytes of [out], from
  /// column [from] on, up to the first that Daravel has to write itself.
  /// [bytes] and [cells] are those of the result, [first] is the place of
  /// the row in [cells].
  ///
  /// Returns that column (their number when there is none) times
  /// [columnUnit], plus the length of [out] then. A column [out] has no room
  /// for is one that Daravel writes.
  int write(
    Uint8List plan,
    Uint8List bytes,
    Int32List cells,
    int first,
    int from,
    Uint8List out,
    int at,
  );

  /// What the column in the answer of [write] is multiplied with.
  static const int columnUnit = 1 << 40;
}

/// A column as [JsonCells.plan] takes it.
@experimental
typedef JsonCell = ({int cellKind, JsonCellForm form, Uint8List key});

/// How a column is written.
@experimental
enum JsonCellForm {
  /// Not at all.
  hidden,

  /// By Daravel: an accessor, a cast that is none of the others.
  other,

  /// A string or a number as it is.
  plain,

  /// A number, where the column holds one.
  integer,

  /// A string, where the column holds one.
  string,

  /// The moment of a date, with its time.
  dateTime,

  /// The day of a date.
  date,
}
