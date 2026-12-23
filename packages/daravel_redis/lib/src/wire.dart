import 'dart:convert';
import 'dart:typed_data';

/// The bytes a connection has to write: commands as RESP arrays of bulk
/// strings, one behind the other in one buffer that is used again.
final class CommandBuffer {
  static const int _smallest = 4096;

  /// Above this size the buffer is not kept once it is written.
  static const int _kept = 256 * 1024;

  Uint8List _bytes = Uint8List(_smallest);
  int _length = 0;

  /// The buffer; the first [length] bytes are commands.
  Uint8List get bytes => _bytes;

  /// How many bytes of [bytes] are in use.
  int get length => _length;

  /// Appends one command. [args] are strings, numbers or raw bytes
  /// (`List<int>`). One that cannot be written (a `toString` that throws)
  /// leaves nothing of the command behind.
  void add(List<Object?> args) {
    final start = _length;
    try {
      _reserve(16);
      _head(0x2A, args.length);
      for (var i = 0; i < args.length; i++) {
        final arg = args[i];
        if (arg is String) {
          _text(arg);
        } else if (arg is List<int>) {
          _raw(arg);
        } else {
          _text('${arg ?? ''}');
        }
      }
    } on Object {
      _length = start;
      rethrow;
    }
  }

  /// Drops everything after the first [length] bytes.
  void truncate(int length) => _length = length;

  /// Drops the first [count] bytes.
  void discard(int count) {
    if (count == _length) {
      _length = 0;
      if (_bytes.length > _kept) {
        _bytes = Uint8List(_smallest);
      }
      return;
    }
    _bytes.setRange(0, _length - count, _bytes, count);
    _length -= count;
  }

  /// The commands, in a list of their own.
  Uint8List take() {
    final out = Uint8List.sublistView(_bytes, 0, _length);
    _bytes = Uint8List(0);
    _length = 0;
    return out;
  }

  void _reserve(int more) {
    final needed = _length + more;
    if (needed > _bytes.length) {
      final doubled = _bytes.length * 2;
      _bytes = Uint8List(needed > doubled ? needed : doubled)
        ..setRange(0, _length, _bytes);
    }
  }

  /// `$<size>\r\n` ([type] `$`) or `*<size>\r\n`; the room is reserved.
  void _head(int type, int size) {
    final bytes = _bytes;
    var at = _length;
    bytes[at++] = type;
    if (size < 10) {
      bytes[at++] = 0x30 + size;
    } else {
      var digits = 1;
      for (var rest = size; rest >= 10; rest ~/= 10) {
        digits++;
      }
      var rest = size;
      for (var i = at + digits - 1; i >= at; i--) {
        final next = rest ~/ 10;
        bytes[i] = 0x30 + rest - next * 10;
        rest = next;
      }
      at += digits;
    }
    bytes[at] = 13;
    bytes[at + 1] = 10;
    _length = at + 2;
  }

  /// Longer texts are left to the converter of `dart:convert`.
  static const int _short = 256;

  void _text(String text) {
    final size = text.length;
    if (size > _short) {
      _raw(utf8.encode(text));
      return;
    }
    _reserve(size + 32);
    final start = _length;
    _head(0x24, size);
    final bytes = _bytes;
    var at = _length;
    for (var i = 0; i < size; i++) {
      final unit = text.codeUnitAt(i);
      if (unit >= 0x80) {
        // More bytes than characters.
        _length = start;
        _raw(utf8.encode(text));
        return;
      }
      bytes[at++] = unit;
    }
    bytes[at] = 13;
    bytes[at + 1] = 10;
    _length = at + 2;
  }

  void _raw(List<int> value) {
    final size = value.length;
    _reserve(size + 32);
    _head(0x24, size);
    _bytes.setRange(_length, _length + size, value);
    _length += size;
    _bytes[_length++] = 13;
    _bytes[_length++] = 10;
  }
}
