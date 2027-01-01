import 'dart:async';
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

/// Uncompresses a gzip body. Unlike `gzip.decoder`, and curl, which take what
/// has come for all of it, this fails when the body ends in the middle, as
/// that of a server that died with an orderly end of its connection.
final class Unzipped implements EventSink<List<int>> {
  Unzipped(this._out);

  final EventSink<List<int>> _out;
  final RawZLibFilter _filter = RawZLibFilter.inflateFilter(gzip: true);

  /// The length of the body so far, and of what it became.
  int _length = 0;
  int _given = 0;

  /// What came of the piece that is read and is not handed on yet. A part may
  /// seem to begin at every third byte, and give as many at a time: each would
  /// be a write to a file, a turn of the event loop.
  final BytesBuilder _ready = BytesBuilder(copy: false);

  /// With as many it is handed on before the piece is at its end: a small one
  /// may become a thousand times as much.
  static const int _mostReady = 1 << 16;

  /// What had been given at each place where a part may begin. The filter
  /// drops what is behind a part without a word when that part ends in a
  /// piece that gives nothing: a body of parts alone ends in the length of
  /// what its last one became.
  final List<int> _starts = [0];

  /// With as many, such as those of files in an archive, it is not asked.
  static const int _mostStarts = 4096;

  /// The flags of its first header, and its last four bytes as a number: at
  /// the end of a part, the length of what that part became. Whether another
  /// part may have begun.
  int _flags = 0;
  int _last = 0;
  bool _hasMore = false;

  /// One byte, compressed. zlib does not say whether it is at an end; behind a
  /// whole body it reads this as one more part, and only then gives that byte.
  static final Uint8List _mark = Uint8List.fromList(gzip.encode([_marked]));

  /// The same where the body may end in an extra field of a header. zlib reads
  /// the mark as what is left of that, and a field that misses just the length
  /// of the header above would leave the byte. The header here has the longest
  /// field there can be, and so is longer. That takes zlib a few microseconds
  /// more.
  static final Uint8List _longMark = Uint8List.fromList([
    ...[0x1f, 0x8b, 8, 4], // gzip, deflate, an extra field
    ...[0xff, 0xff, 0xff, 0xff, 0xff, 0xff], // Read by nobody.
    ...[0xff, 0xff], ...Uint8List(0xffff),
    ..._mark.skip(10),
  ]);
  static const int _marked = 0x78;

  @override
  void add(List<int> event) {
    if (event.isEmpty) return;
    if (_length <= 3 && _length + event.length > 3) {
      _flags = event[3 - _length];
    }
    for (final byte in event.skip(max(0, event.length - 4))) {
      _last = _last >> 8 | byte << 24;
    }
    final piece = event is Uint8List ? event : Uint8List.fromList(event);
    try {
      _read(piece);
    } finally {
      // Also what came before the place where it is found to be broken.
      _handOn();
    }
    _length += piece.length;
  }

  void _read(Uint8List piece) {
    // The first part begins with the body, another may with any other piece.
    if (_nextPart(piece, _length == 0 ? 1 : 0) case final more
        when more < piece.length) {
      _hasMore = true;
      if (more > 0) _unzip(piece, 0, more);
      for (var at = more; at < piece.length;) {
        final next = _nextPart(piece, at + 1);
        if (_given != _starts.last && _starts.length < _mostStarts) {
          _starts.add(_given);
        }
        _unzip(piece, at, next);
        at = next;
      }
    } else {
      _unzip(piece, 0, piece.length);
    }
  }

  void _handOn() {
    if (_ready.isNotEmpty) _out.add(_ready.takeBytes());
  }

  void _unzip(Uint8List piece, int from, int to) {
    _filter.process(piece, from, to);
    List<int>? bytes;
    while ((bytes = _filter.processed()) != null) {
      _given += bytes!.length;
      _ready.add(bytes);
      if (_ready.length >= _mostReady) _handOn();
    }
  }

  /// Where a part may begin in [bytes], from [at] on, or their end. The filter
  /// is given no more at once: where a part ends without giving anything, for
  /// it is empty or only its end has come, it drops what is behind it. The
  /// same three bytes in the data of a part do no harm.
  static int _nextPart(Uint8List bytes, int at) {
    final end = bytes.length;
    // Only every third byte is looked at, as long as it is none of the three.
    while (at + 2 < end) {
      final third = bytes[at + 2];
      if (third == 0x8b) {
        at += 1;
      } else if (third == 0x1f) {
        at += 2;
      } else if (third == 8 && bytes[at + 1] == 0x8b && bytes[at] == 0x1f) {
        return at;
      } else {
        at += 3;
      }
    }
    // The first one or two of them may be the last of the piece.
    for (; at < end; at++) {
      if (bytes[at] == 0x1f && (at + 1 == end || bytes[at + 1] == 0x8b)) break;
    }
    return at;
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _out.addError(error, stackTrace);

  @override
  void close() {
    // Without a body, as the answer to a HEAD.
    if (_length > 0 && !_isWhole()) {
      _out.addError(
        const HttpException('The compressed body was cut short'),
        StackTrace.current,
      );
    } else if (_length > 0 && !_endsInItsLength) {
      _out.addError(
        const FormatException('Something is behind the compressed body'),
        StackTrace.current,
      );
    }
    _out.close();
  }

  bool get _endsInItsLength =>
      _starts.length == _mostStarts ||
      _starts.any((start) => _last == (_given - start) & 0xffffffff);

  bool _isWhole() {
    var isMarked = false;
    // One part that is whole, as nearly every body: no header but the first.
    final isOne = !_hasMore && _flags & 4 == 0 && _last == _given & 0xffffffff;
    final mark = isOne ? _mark : _longMark;
    try {
      _filter.process(mark, 0, mark.length);
      List<int>? bytes;
      while ((bytes = _filter.processed(end: true)) != null) {
        // Not all of it is read: what was cut in its data can make a lot of
        // the mark.
        if (isMarked || bytes!.length != 1 || bytes.single != _marked) {
          return false;
        }
        isMarked = true;
      }
    } on FormatException {
      return false;
    }
    return isMarked;
  }
}
