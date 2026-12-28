// Daravel's own (not part of mysql_dart): the columns of a result, kept from
// one execution of a statement to the next. See
// packages/daravel_mysql/lib/src/wire/VENDORED.md.
// @dart=3.6

import 'dart:typed_data';

import '../../mysql_protocol.dart';
import 'column_utils.dart';
import 'row_reader.dart';

/// The columns of a result, and the bytes the server described them with.
///
/// A server describes the columns again for every execution. Whoever keeps
/// this and gives it back ([RowsWanted.known]) has the next description
/// compared with it instead of read, and gets the same object while the
/// server sends the same.
final class ResultColumns {
  ResultColumns._(this.packets, this._bytes);

  /// The columns, in the order of the values of a row.
  final List<MySQLColumnDefinitionPacket> packets;

  /// The payload of each of [packets].
  final List<Uint8List> _bytes;

  /// For each column whether [readTextRow] gives its bytes.
  late final List<bool> binary = [
    for (final column in packets) columnShouldBeBinary(column),
  ];

  /// For each column whether [readBinaryRow] gives its text.
  late final List<bool> textual = [
    for (final column in packets) columnShouldBeTextual(column),
  ];

  /// For each column whether its values are integers.
  late final List<bool> integers = [
    for (final column in packets) columnIsInteger(column),
  ];

  /// What its keeper has worked out for these columns; the client does not
  /// read it.
  Object? plan;
}

/// Takes the rows of one result, in place of the lists of values the client
/// makes otherwise.
abstract interface class RowCollector {
  /// The next row: its payload is `buffer[start..end)`, valid during the
  /// call only.
  void add(Uint8List buffer, int start, int end);

  /// The values of each row that has come.
  Iterable<Iterable<Object?>> get values;
}

/// How the caller of a command wants the rows of its results.
final class RowsWanted {
  const RowsWanted({this.known, this.collect});

  /// The columns this statement had the last time.
  final ResultColumns? known;

  /// Asked once the columns of a result are known; [binary] says which
  /// protocol its rows are in. Null for the client's own rows.
  final RowCollector? Function(
    ResultColumns columns,
    ResultColumns? known, {
    required bool binary,
  })? collect;
}

/// Reads the descriptions of the [_count] columns of one result.
final class ColumnsReader {
  ColumnsReader(this._known, this._count)
      : _same = _known != null && _known.packets.length == _count;

  final ResultColumns? _known;
  final int _count;

  /// Whether every description so far was that of [_known].
  bool _same;
  int _read = 0;
  final List<MySQLColumnDefinitionPacket> _packets = [];
  final List<Uint8List> _bytes = [];

  /// The next description, the payload `buffer[start..end)`; the columns
  /// once this was the last.
  ResultColumns? add(Uint8List buffer, int start, int end) {
    final at = _read++;
    if (_same) {
      if (_equal(_known!._bytes[at], buffer, start, end)) {
        return _read == _count ? _known : null;
      }
      _same = false;
      _packets.addAll(_known.packets.take(at));
      _bytes.addAll(_known._bytes.take(at));
    }
    final bytes = buffer.sublist(start, end);
    _packets.add(MySQLColumnDefinitionPacket.decode(bytes));
    _bytes.add(bytes);
    return _read == _count ? ResultColumns._(_packets, _bytes) : null;
  }

  static bool _equal(Uint8List known, Uint8List buffer, int start, int end) {
    if (known.length != end - start) {
      return false;
    }
    for (var i = 0; i < known.length; i++) {
      if (known[i] != buffer[start + i]) {
        return false;
      }
    }
    return true;
  }
}
