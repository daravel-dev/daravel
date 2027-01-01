import 'dart:typed_data';

/// The targets of requests as [Uri]s, those that come again and again read
/// once: most requests of an application name the same few, and to read one
/// costs more than anything else of a request before it is handed over.
///
/// A target is kept when it comes a second time with no other of its place in
/// between, so that targets which come once push nothing out. None with a
/// query is, which may say something that must not stay in memory, and is
/// seldom the same twice. An [Uri] does not change, so requests may share it.
final class RecentTargets {
  /// Reads a target with [_read] when it is not kept.
  RecentTargets(this._read);

  final Uri Function(String target) _read;

  /// How many are kept, a power of 2.
  static const int _most = 256;

  /// The longest that is kept.
  static const int longest = 64;

  final List<ByteData> _bytes = List.filled(_most, ByteData(0));
  final List<Uri?> _uris = List.filled(_most, null);

  /// What came to each place last and was not kept.
  final Uint32List _seen = Uint32List(_most);

  /// The target of [length] bytes from [at] on in [b], which [data] views.
  Uri read(Uint8List b, ByteData data, int at, int length) {
    if (length == 0 || length > longest) {
      return _read(String.fromCharCodes(b, at, at + length));
    }
    // Its length and three of its bytes: in most applications the end tells
    // one from another. What it finds is compared whole.
    final end = at + length;
    final hash =
        (length |
            b[end - 1] << 7 |
            b[at + (length * 3 >> 2)] << 15 |
            b[at + (length >> 1)] << 23) *
        0x9E3779B1;
    final place = hash >>> 24 & _most - 1;
    final kept = _bytes[place];
    if (kept.lengthInBytes == length && _isSame(kept, data, at, length)) {
      return _uris[place]!;
    }
    final target = String.fromCharCodes(b, at, end);
    final uri = _read(target);
    if (uri.hasQuery) {
      return uri;
    }
    // Of all its bytes: `/users/12/posts` is not the second of
    // `/users/34/posts`.
    final mark = target.hashCode & 0xFFFFFFFF;
    if (_seen[place] != mark) {
      _seen[place] = mark;
    } else {
      _bytes[place] = ByteData.sublistView(
        Uint8List.fromList(Uint8List.sublistView(b, at, end)),
      );
      _uris[place] = uri;
    }
    return uri;
  }

  /// Eight bytes at once: one by one costs as much for each of them. The
  /// last eight lie over those before.
  static bool _isSame(ByteData kept, ByteData data, int at, int length) {
    if (length < 8) {
      for (var i = 0; i < length; i++) {
        if (kept.getUint8(i) != data.getUint8(at + i)) return false;
      }
      return true;
    }
    final last = length - 8;
    for (var i = 0; i < last; i += 8) {
      if (kept.getUint64(i, Endian.host) !=
          data.getUint64(at + i, Endian.host)) {
        return false;
      }
    }
    return kept.getUint64(last, Endian.host) ==
        data.getUint64(at + last, Endian.host);
  }
}
