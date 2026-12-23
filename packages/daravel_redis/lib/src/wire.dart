import 'dart:convert';
import 'dart:typed_data';

/// The arguments of a command as a connection writes them: texts, numbers and
/// bytes, and nothing of the caller's left to run. A `toString` or a list of
/// the caller's own may send a command itself, so it is asked before the
/// first byte of this one is written, never between two of them.
extension type RedisArgs._(List<Object?> _args) implements List<Object?> {
  /// [args] as they are now, in a list of its own. Throws what a `toString`
  /// or a list among them throws.
  ///
  /// Typed bytes are copied, since the caller can still change them while the
  /// connection opens or before the command is sent once more. Those of a
  /// command that is written at once, and only once, need no copy ([atOnce]).
  factory RedisArgs.of(List<Object?> args, {bool atOnce = false}) {
    final now = List<Object?>.filled(args.length, null);
    for (var i = 0; i < now.length; i++) {
      final arg = args[i];
      now[i] = arg is String ? arg : one(arg, atOnce: atOnce);
    }
    return RedisArgs._(now);
  }

  /// [args] itself: a list that nobody else holds, of texts, numbers and what
  /// [one] has made. Nothing is looked at again, on the way of every command
  /// that the framework sends itself.
  RedisArgs.settled(this._args)
    : assert(
        _args.every((arg) => arg == null || _isSettled(arg)),
        'Not text, a number or bytes: $_args',
      );

  static bool _isSettled(Object arg) =>
      arg is String || arg is num || arg is Uint8List;

  /// One argument as it is now ([RedisArgs.of]).
  static Object? one(Object? arg, {bool atOnce = false}) => switch (arg) {
    null || String() || num() => arg,
    Uint8List() when atOnce => arg,
    final List<int> bytes => Uint8List.fromList(bytes),
    _ => '$arg',
  };

  /// How long this command may block on the server: null when it does not,
  /// [Duration.zero] when it does without limit.
  Duration? get blocks {
    if (isEmpty) {
      return null;
    }
    Duration seconds(String value) {
      final parsed = double.tryParse(value);
      return parsed == null || parsed <= 0
          ? Duration.zero
          : Duration(microseconds: (parsed * 1000000).round());
    }

    Duration milliseconds(String value) {
      final parsed = int.tryParse(value);
      return parsed == null || parsed <= 0
          ? Duration.zero
          : Duration(milliseconds: parsed);
    }

    switch (text(0).toUpperCase()) {
      case 'BLPOP' ||
              'BRPOP' ||
              'BRPOPLPUSH' ||
              'BLMOVE' ||
              'BZPOPMIN' ||
              'BZPOPMAX'
          when length > 2:
        return seconds(text(length - 1));
      case 'BLMPOP' || 'BZMPOP' when length > 1:
        return seconds(text(1));
      case 'WAIT' when length > 2:
        return milliseconds(text(2));
      case 'WAITAOF' when length > 3:
        return milliseconds(text(3));
      case 'XREAD' || 'XREADGROUP':
        for (var i = 1; i < length - 1; i++) {
          final option = text(i).toUpperCase();
          if (option == 'STREAMS') {
            return null;
          }
          if (option == 'BLOCK') {
            return milliseconds(text(i + 1));
          }
        }
        return null;
    }
    return null;
  }

  /// The argument at [index] as the text the server reads.
  String text(int index) => switch (_args[index]) {
    final String text => text,
    final Uint8List bytes => utf8.decode(bytes, allowMalformed: true),
    final other => '${other ?? ''}',
  };
}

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

  /// Appends one command. One that cannot be written (no memory for it)
  /// leaves nothing of the command behind.
  void add(RedisArgs args) {
    final start = _length;
    try {
      _reserve(16);
      _head(0x2A, args.length);
      for (var i = 0; i < args.length; i++) {
        final arg = args[i];
        if (arg is String) {
          _text(arg);
        } else if (arg is Uint8List) {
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
