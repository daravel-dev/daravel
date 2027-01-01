import 'dart:convert';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'column_rows.dart';
import 'result_buffer.dart';
import 'row_buffer.dart';

/// A `SELECT` that a `SqliteDriver` runs again and again: its statement stays
/// prepared, and with it what its columns are.
///
/// Reading is one synchronous call from the first step to the reset, so
/// between two of them the statement holds no lock and no snapshot.
final class SqliteSelect {
  /// Takes over [_statement], which is new.
  SqliteSelect(this._statement)
    : _handle = _statement.handle.cast(),
      _bound = List<Object?>.filled(_statement.parameterCount, null);

  final PreparedStatement _statement;
  final Pointer<Void> _handle;

  /// What each parameter is bound to; a new statement has NULL everywhere.
  final List<Object?> _bound;

  /// A longer text is not left bound to a statement that waits for its next
  /// run.
  static const int _longText = 4 * 1024;
  bool _holdsLongText = false;

  /// Whether a long text is bound still.
  bool get holdsLongText => _holdsLongText;

  /// How many rows the last run had read when it ended, by an error too.
  int rowsRead = 0;

  /// The names of the columns, and their UTF-8 with a NUL behind each.
  List<String> _names = const [];
  Uint8List _nameBytes = Uint8List(0);
  bool _hasEachNameOnce = true;

  /// The [CellKind] of each column, as the rows so far have shown it.
  Uint8List _kinds = Uint8List(0);

  /// The kind of a column that had no value yet.
  static const int _unknown = 255;

  /// The columns, the same object until they or their kinds change.
  ColumnTable? _table;
  final RowBufferSize _size = RowBufferSize();

  /// Runs the statement with [values], for maps or [byPosition] as
  /// [ColumnSelect] has them. Null, with nothing run, when [values] are not
  /// as many as the parameters or one is of a rare type.
  List<Map<String, Object?>>? read(
    List<Object?> values, {
    required bool byPosition,
  }) {
    rowsRead = 0;
    if (!_bind(values)) {
      // Those before the rare one are bound already.
      if (_holdsLongText) {
        _letGoOfTexts();
      }
      return null;
    }
    final raw = _statement.raw;
    try {
      var hasRow = raw.step();
      // Not before the first step, which compiles the statement anew when the
      // schema has changed.
      _lookAtColumns();
      if (byPosition && _hasEachNameOnce) {
        return _inBuffer(hasRow);
      }
      final names = _names;
      final rows = <Map<String, Object?>>[];
      for (; hasRow; hasRow = raw.step()) {
        // The last column of a name wins, in the place of the first.
        rows.add({
          for (var i = 0; i < names.length; i++) names[i]: _valueOf(i),
        });
        rowsRead++;
      }
      return rows;
    } finally {
      _statement.reset();
      if (_holdsLongText) {
        _letGoOfTexts();
      }
    }
  }

  /// Ends the statement.
  void close() => _statement.close();

  /// Binds [values] where they are others than those of the run before.
  ///
  /// That is more than the work saved: SQLite looks at the value of a `LIMIT`
  /// while it plans, and compiles the statement again once such a parameter
  /// is bound, to the same value too.
  bool _bind(List<Object?> values) {
    final bound = _bound;
    if (values.length != bound.length) {
      return false;
    }
    final raw = _statement.raw;
    for (var i = 0; i < bound.length; i++) {
      final value = values[i];
      switch (value) {
        case int():
          if (bound[i] case final int known when known == value) {
            continue;
          }
          raw.bindInt64(i + 1, value);
        case String():
          if (bound[i] case final String known when known == value) {
            continue;
          }
          raw.bindText(i + 1, value);
          _holdsLongText = _holdsLongText || value.length > _longText;
        case null:
          if (bound[i] == null) {
            continue;
          }
          raw.bindNull(i + 1);
        case double():
          raw.bindDouble(i + 1, value);
        default:
          return false;
      }
      bound[i] = value;
    }
    // For the message of an error.
    raw.debugParameters = values;
    return true;
  }

  void _letGoOfTexts() {
    final raw = _statement.raw;
    for (var i = 0; i < _bound.length; i++) {
      if (_bound[i] is String) {
        raw.bindNull(i + 1);
        _bound[i] = null;
      }
    }
    raw.debugParameters = const [];
    _holdsLongText = false;
  }

  void _lookAtColumns() {
    final raw = _statement.raw;
    final count = raw.columnCount;
    if (count == _names.length && _hasTheseNames(count)) {
      return;
    }
    final names = _names = [for (var i = 0; i < count; i++) raw.columnName(i)];
    _nameBytes = utf8.encode([for (final name in names) '$name\u0000'].join());
    _hasEachNameOnce = names.toSet().length == count;
    _kinds = Uint8List(count)..fillRange(0, count, _unknown);
    _table = null;
  }

  /// Whether the columns have [_names] still: compared as SQLite holds them,
  /// for a string of each takes longer than the rest of a small query.
  bool _hasTheseNames(int count) {
    if (!_readsMemory) {
      final raw = _statement.raw;
      for (var i = 0; i < count; i++) {
        if (raw.columnName(i) != _names[i]) {
          return false;
        }
      }
      return true;
    }
    final known = _nameBytes;
    var at = 0;
    for (var i = 0; i < count; i++) {
      final name = _columnName(_handle, i);
      if (name == nullptr) {
        return false;
      }
      // Up to the NUL and no further: it is a difference to any other byte.
      for (var j = 0; ; j++) {
        final byte = name[j];
        if (byte != known[at++]) {
          return false;
        }
        if (byte == 0) {
          break;
        }
      }
    }
    return true;
  }

  /// The rows as a [ResultBuffer], or as [ColumnRows] when they are too big
  /// for one.
  List<Map<String, Object?>> _inBuffer(bool hasRow) {
    final raw = _statement.raw;
    if (!_readsMemory) {
      return ColumnRows.of(_tableOf(), _lists(hasRow));
    }
    final statement = _handle;
    final kinds = _kinds;
    final count = kinds.length;
    final rows = RowBuffer(_size);
    // Where the next cell goes, and up to where one may go without a look at
    // [rows]: most rows come into the room that those of the last run took.
    var size = 0;
    // The bytes of the texts and blobs in [RowBuffer.boxed].
    var boxed = 0;
    var room = min(rows.bytes.length, ResultBuffer.mostBytes);
    for (; hasRow; hasRow = raw.step()) {
      final cells = rows.roomFor(0, count);
      var at = 2 * rows.length * count;
      for (var i = 0; i < count; i++, at += 2) {
        final type = _columnType(statement, i);
        if (type == SqlType.SQLITE_NULL) {
          cells[at] = -1;
          continue;
        }
        var kind = _kindOf(type);
        if (kind != kinds[i]) {
          kind = _meet(i, kind, rows);
        }
        if (kind == CellKind.boxed) {
          final value = _valueOf(i);
          if (type == SqlType.SQLITE_TEXT || type == SqlType.SQLITE_BLOB) {
            boxed += _columnBytes(statement, i);
            if (size + boxed > ResultBuffer.mostBytes) {
              return ColumnRows.of(
                _tableOf(),
                rows.lists(_tableOf())..addAll(_lists(true)),
              );
            }
          }
          cells[at] = rows.boxed.length;
          rows.boxed.add(value);
          continue;
        }
        // The text first: only then its length is that of UTF-8.
        final text = kind == CellKind.text ? _columnText(statement, i) : 0;
        final length = kind == CellKind.text || kind == CellKind.bytes
            ? _columnBytes(statement, i)
            : 8;
        final start = size;
        size += length;
        if (size > room) {
          rows.size = start;
          if (!rows.takes(length)) {
            return ColumnRows.of(
              _tableOf(),
              rows.lists(_tableOf())..addAll(_lists(true)),
            );
          }
          rows.roomFor(length, count);
          room = min(rows.bytes.length, ResultBuffer.mostBytes);
        }
        switch (kind) {
          case CellKind.text:
            if (!_copyAscii(text, length, rows, start)) {
              // Refused as ever when it is no UTF-8.
              utf8.decode(
                Uint8List.sublistView(rows.bytes, start, start + length),
              );
            }
          case CellKind.int64Le:
            rows.data.setInt64(
              start,
              _columnInt64(statement, i),
              Endian.little,
            );
          case CellKind.float64Le:
            rows.data.setFloat64(start, raw.columnDouble(i), Endian.little);
          default:
            raw.columnBlobInto(i, rows.bytes, start);
        }
        cells[at] = start;
        cells[at + 1] = size;
      }
      rows
        ..size = size
        ..length += 1;
      rowsRead++;
    }
    return rows.result(_tableOf());
  }

  static int _kindOf(int type) => switch (type) {
    SqlType.SQLITE_INTEGER => CellKind.int64Le,
    SqlType.SQLITE_FLOAT => CellKind.float64Le,
    SqlType.SQLITE_TEXT => CellKind.text,
    _ => CellKind.bytes,
  };

  /// A value of [kind] in a [column] that had none of it yet; the kind it is
  /// read as. SQLite has a type for each value, not for a column: one with
  /// two of them (a `NUMERIC` with 1 and 0.5) holds values from then on.
  int _meet(int column, int kind, RowBuffer rows) {
    final known = _kinds[column];
    if (known == CellKind.boxed) {
      return known;
    }
    if (known == _unknown) {
      _kinds[column] = kind;
      if (kind != CellKind.text) {
        _table = null;
      }
      return kind;
    }
    final bytes = rows.bytes;
    final data = ByteData.sublistView(bytes);
    final cells = rows.cells;
    final count = _kinds.length;
    for (var i = 0; i < rows.length; i++) {
      final at = 2 * (i * count + column);
      final start = cells[at];
      if (start >= 0) {
        cells[at] = rows.boxed.length;
        rows.boxed.add(readCell(known, bytes, data, start, cells[at + 1]));
      }
    }
    _table = null;
    return _kinds[column] = CellKind.boxed;
  }

  /// The columns with their kinds; one without a value counts as text.
  ColumnTable _tableOf() => _table ??= ColumnTable(
    _names,
    Uint8List.fromList([
      for (final kind in _kinds) kind == _unknown ? CellKind.text : kind,
    ]),
  );

  /// The values of the row the statement stands on and of all behind it.
  List<List<Object?>> _lists(bool hasRow) {
    final raw = _statement.raw;
    final rows = <List<Object?>>[];
    for (; hasRow; hasRow = raw.step()) {
      rows.add([for (var i = 0; i < _names.length; i++) _valueOf(i)]);
      rowsRead++;
    }
    return rows;
  }

  Object? _valueOf(int column) {
    final raw = _statement.raw;
    return switch (raw.columnType(column)) {
      SqlType.SQLITE_INTEGER => raw.columnInt64(column),
      SqlType.SQLITE_TEXT => raw.columnText(column),
      SqlType.SQLITE_FLOAT => raw.columnDouble(column),
      SqlType.SQLITE_BLOB => raw.columnBlob(column),
      _ => null,
    };
  }

  /// Copies the [length] bytes at the address [from] behind the first [at] of [rows];
  /// whether they are all ASCII.
  static bool _copyAscii(int from, int length, RowBuffer rows, int at) {
    final to = rows.data;
    var seen = 0;
    var i = 0;
    if (_loadsAnywhere && length >= 8) {
      // The last eight bytes overlap those before them, unless they fit.
      for (final last = length - 8; ; i = min(i + 8, last)) {
        final word = Pointer<Uint64>.fromAddress(from + i).value;
        seen |= word;
        to.setUint64(at + i, word, Endian.host);
        if (i == last) {
          return seen & -0x7F7F7F7F7F7F7F80 == 0;
        }
      }
    }
    for (; i < length; i++) {
      final byte = Pointer<Uint8>.fromAddress(from + i).value;
      seen |= byte;
      to.setUint8(at + i, byte);
    }
    return seen & -0x7F7F7F7F7F7F7F80 == 0;
  }

  /// Whether this processor loads eight bytes from any address.
  static final bool _loadsAnywhere = switch (Abi.current()) {
    Abi.linuxX64 ||
    Abi.linuxArm64 ||
    Abi.macosX64 ||
    Abi.macosArm64 ||
    Abi.windowsX64 ||
    Abi.windowsArm64 => true,
    _ => false,
  };

  /// Whether the functions below are found where `package:sqlite3` has them;
  /// without them a row is read through its interface.
  static final bool _readsMemory = _finds();

  static bool _finds() {
    try {
      Native.addressOf<NativeFunction<_OfColumn>>(_columnType);
      Native.addressOf<NativeFunction<_OfColumn>>(_columnBytes);
      Native.addressOf<NativeFunction<Int64 Function(Pointer<Void>, Int)>>(
        _columnInt64,
      );
      Native.addressOf<NativeFunction<_AddressOfColumn>>(_columnText);
      Native.addressOf<NativeFunction<_NameOfColumn>>(_columnName);
      return true;
    } on ArgumentError {
      return false;
    }
  }
}

// The functions of SQLite that a row is read with, called as leaves: none of
// them waits, or calls back into Dart. What a pointer leads to is copied
// before the next call for the same column, let alone the next step.

const _library = 'package:sqlite3/src/ffi/libsqlite3.g.dart';

typedef _OfColumn = Int Function(Pointer<Void>, Int);
typedef _AddressOfColumn = IntPtr Function(Pointer<Void>, Int);
typedef _NameOfColumn = Pointer<Uint8> Function(Pointer<Void>, Int);

@Native<_OfColumn>(
  symbol: 'sqlite3_column_type',
  assetId: _library,
  isLeaf: true,
)
external int _columnType(Pointer<Void> statement, int column);

@Native<_OfColumn>(
  symbol: 'sqlite3_column_bytes',
  assetId: _library,
  isLeaf: true,
)
external int _columnBytes(Pointer<Void> statement, int column);

@Native<Int64 Function(Pointer<Void>, Int)>(
  symbol: 'sqlite3_column_int64',
  assetId: _library,
  isLeaf: true,
)
external int _columnInt64(Pointer<Void> statement, int column);

// The address as a number: as a pointer it is an object for each text.
@Native<_AddressOfColumn>(
  symbol: 'sqlite3_column_text',
  assetId: _library,
  isLeaf: true,
)
external int _columnText(Pointer<Void> statement, int column);

@Native<_NameOfColumn>(
  symbol: 'sqlite3_column_name',
  assetId: _library,
  isLeaf: true,
)
external Pointer<Uint8> _columnName(Pointer<Void> statement, int column);
