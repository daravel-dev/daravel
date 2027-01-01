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

  /// [_bytes], to be read eight at a time.
  late final List<ByteData> _data = [
    for (final bytes in _bytes) ByteData.sublistView(bytes),
  ];

  /// The packets of all columns as they follow the number of them: each of
  /// [_bytes] behind its length and its place in the answer.
  late final Uint8List _packed = () {
    final packed = BytesBuilder(copy: false);
    for (final (i, bytes) in _bytes.indexed) {
      final length = bytes.length;
      packed
        ..add([length, length >> 8, length >> 16, i + 2])
        ..add(bytes);
    }
    return packed.takeBytes();
  }();

  /// [_packed], eight bytes at a time, and the last eight of it.
  late final Int64List _words =
      _packed.buffer.asInt64List(0, _packed.length ~/ 8);
  late final int _lastWord =
      ByteData.sublistView(_packed).getInt64(_packed.length - 8, Endian.host);

  /// Whether [_packed] stands in [data] from [at] on, which has as many bytes.
  bool _isAt(ByteData data, int at) {
    final words = _words;
    for (var i = 0; i < words.length; i++) {
      if (words[i] != data.getInt64(at + 8 * i, Endian.host)) {
        return false;
      }
    }
    return data.getInt64(at + _packed.length - 8, Endian.host) == _lastWord;
  }

  /// How many there are, as a result has it.
  late final BigInt count = BigInt.from(packets.length);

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

  // The buffer of the last description, mostly that of the next too.
  Uint8List? _buffer;
  ByteData _data = _nothing;
  static final ByteData _nothing = ByteData(0);
  int _read = 0;
  final List<MySQLColumnDefinitionPacket> _packets = [];
  final List<Uint8List> _bytes = [];

  /// The columns that [pass] has passed over.
  ResultColumns get known => _known!;

  /// Where in [buffer] the packets of all columns end that begin at [offset],
  /// when they are those of [known]; else [offset], and nothing is read.
  int pass(Uint8List buffer, int offset) {
    if (!_same || _read != 0 || _count == 0) {
      return offset;
    }
    final known = _known!;
    final end = offset + known._packed.length;
    if (end > buffer.length) {
      return offset;
    }
    _buffer = buffer;
    _data = ByteData.sublistView(buffer);
    if (!known._isAt(_data, offset)) {
      return offset;
    }
    _read = _count;
    return end;
  }

  /// The next description, the payload `buffer[start..end)`; the columns
  /// once this was the last.
  ResultColumns? add(Uint8List buffer, int start, int end) {
    final at = _read++;
    if (_same) {
      if (!identical(buffer, _buffer)) {
        _buffer = buffer;
        _data = ByteData.sublistView(buffer);
      }
      if (_equal(_known!._data[at], _data, start, end)) {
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

  static bool _equal(ByteData known, ByteData data, int start, int end) {
    final length = known.lengthInBytes;
    if (length != end - start) {
      return false;
    }
    var i = 0;
    for (; i + 8 <= length; i += 8) {
      if (known.getInt64(i, Endian.little) !=
          data.getInt64(start + i, Endian.little)) {
        return false;
      }
    }
    for (; i < length; i++) {
      if (known.getUint8(i) != data.getUint8(start + i)) {
        return false;
      }
    }
    return true;
  }
}
