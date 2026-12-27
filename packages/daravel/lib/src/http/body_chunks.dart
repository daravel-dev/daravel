import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// The chunks of a body, kept until they are taken as one list.
///
/// In chunked transfer coding the client chooses how long they are, one byte
/// if it likes, and `dart:io` hands on each as a view of what it read from
/// the socket: some fifty bytes for the view alone. Small ones are therefore
/// copied, one behind the other. Larger ones, as nearly every body has them,
/// are kept as they are, and so is the first, which is often the whole body.
@internal
final class BodyChunks {
  /// A chunk of fewer bytes is a small one.
  static const int small = 1024;

  /// How many bytes of small chunks are put together at most.
  static const int most = 64 * 1024;

  final BytesBuilder _pieces = BytesBuilder(copy: false);

  /// The small chunks that came after the last of [_pieces], up to [_end].
  Uint8List _buffer = _none;
  int _end = 0;
  static final Uint8List _none = Uint8List(0);

  /// The last read of the socket that a piece is a view of, and the length of
  /// all of them.
  ByteBuffer? _read;
  int _readBytes = 0;

  int get length => _pieces.length + _end;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length != 0;

  void add(List<int> chunk) {
    if (chunk.isEmpty) {
      return; // `package:mime` gives one where the headers of a part end.
    }
    if (chunk.length >= small || isEmpty) {
      _keep(chunk);
      return;
    }
    if (_end + chunk.length > _buffer.length) {
      _makeRoom(chunk.length);
    }
    _buffer.setRange(_end, _end + chunk.length, chunk);
    _end += chunk.length;
  }

  /// All of it, in one list, and none is kept any more.
  Uint8List take() {
    _seal();
    _read = null;
    _readBytes = 0;
    return _pieces.takeBytes();
  }

  /// Adds [chunk] as it is.
  ///
  /// A view keeps all that was read with it, which the client can fill with
  /// what is not the body: the extensions of a chunk have no limit. Once the
  /// reads come to much more than the body, the chunk is copied after all.
  void _keep(List<int> chunk) {
    _seal();
    if (chunk is Uint8List && chunk.buffer != _read) {
      final read = chunk.buffer;
      final body = _pieces.length + chunk.length;
      if (_readBytes + read.lengthInBytes > 2 * body + most) {
        _pieces.add(Uint8List.fromList(chunk));
        return;
      }
      _read = read;
      _readBytes += read.lengthInBytes;
    }
    _pieces.add(chunk);
  }

  /// Makes the small chunks a piece, and the next ones begin another.
  void _seal() {
    if (_end != 0) {
      _pieces.add(Uint8List.sublistView(_buffer, 0, _end));
      _buffer = _none;
      _end = 0;
    }
  }

  void _makeRoom(int length) {
    if (_end + length > most) {
      _seal();
    }
    _buffer = Uint8List(math.min(most, math.max(64, 2 * (_end + length))))
      ..setRange(0, _end, _buffer);
  }
}
