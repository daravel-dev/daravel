import 'dart:convert';
import 'dart:typed_data';

import '../foundation/json_keys.dart';

/// Reads the JSON that clients send, in one pass over its bytes.
///
/// Not exported. It knows less than `dart:convert`: at anything out of the
/// ordinary (what is no JSON, a number with an exponent or of many digits, a
/// text that is not UTF-8, a deep nesting) it gives up, and the caller asks
/// `jsonDecode`, which also has the words for what is wrong. What it does
/// read is what `jsonDecode` makes of the same bytes. Only an object whose
/// [keysCollide] is not to be read at all.
final class JsonReader {
  /// Reads [_bytes], a whole body. It gives up before it opens an array or
  /// object that nests [below] levels deep or deeper.
  JsonReader(this._bytes, {int? below})
    : _deepest = below == null || below > _most ? _most : below - 1;

  final Uint8List _bytes;
  int _at = 0;

  /// Whether [read] could not read the body.
  bool get gaveUp => _gaveUp;
  bool _gaveUp = false;

  /// Whether it [gaveUp] at an object whose keys collide. `jsonDecode` would
  /// read it, and take as long over it as the one who sent it wants.
  bool get keysCollide => _keysCollide;
  bool _keysCollide = false;

  late final KeyAllowance _allowance = KeyAllowance();

  /// The deepest nesting it reads: the calls nest as the body does.
  final int _deepest;
  static const int _most = 64;

  /// The value, or null when it [gaveUp].
  Object? read() {
    final value = _value(0);
    if (!_gaveUp && _next() != -1) {
      return _giveUp();
    }
    return _gaveUp ? null : value;
  }

  Null _giveUp() {
    _gaveUp = true;
    return null;
  }

  /// The first byte from [_at] on that is no white space, which is then
  /// [_at]; -1 at the end.
  @pragma('vm:prefer-inline')
  int _next() {
    final bytes = _bytes;
    var at = _at;
    while (at < bytes.length) {
      final byte = bytes[at];
      if (byte > 0x20 ||
          byte != 0x20 && byte != 0x0A && byte != 0x0D && byte != 0x09) {
        _at = at;
        return byte;
      }
      at++;
    }
    _at = at;
    return -1;
  }

  Object? _value(int depth) {
    final byte = _next();
    switch (byte) {
      case _quote:
        return _string();
      case 0x7B when depth < _deepest:
        return _object(depth + 1);
      case 0x5B when depth < _deepest:
        return _array(depth + 1);
      case 0x74:
        return _word(0x72, 0x75, 0x65) ? true : _giveUp();
      case 0x66:
        // The `a` here, the rest as of any other word.
        if (++_at < _bytes.length && _bytes[_at] == 0x61) {
          return _word(0x6C, 0x73, 0x65) ? false : _giveUp();
        }
        return _giveUp();
      case 0x6E:
        return _word(0x75, 0x6C, 0x6C) ? null : _giveUp();
      default:
        return _number(byte);
    }
  }

  /// Whether the three bytes after the one at [_at] are these; it is then
  /// behind them.
  bool _word(int second, int third, int fourth) {
    final at = _at;
    if (at + 3 < _bytes.length &&
        _bytes[at + 1] == second &&
        _bytes[at + 2] == third &&
        _bytes[at + 3] == fourth) {
      _at = at + 4;
      return true;
    }
    return false;
  }

  Map<String, dynamic>? _object(int depth) {
    final map = <String, dynamic>{};
    ObjectKeys? keys;
    _at++;
    var byte = _next();
    if (byte == 0x7D) {
      _at++;
      return map;
    }
    while (byte == _quote) {
      final key = _string(isKey: true);
      if (key == null || _next() != 0x3A) {
        return _giveUp();
      }
      _at++;
      final value = _value(depth);
      if (_gaveUp) {
        return null;
      }
      map[key] = value;
      if (map.length > ObjectKeys.few) {
        keys ??= ObjectKeys(map, _allowance, _at);
        if (keys.collide(key, map.length, _at)) {
          _keysCollide = true;
          return _giveUp();
        }
      }
      byte = _next();
      _at++;
      if (byte == 0x7D) {
        keys?.end(_at);
        return map;
      }
      if (byte != 0x2C) {
        return _giveUp();
      }
      byte = _next();
    }
    return _giveUp();
  }

  List<dynamic>? _array(int depth) {
    final list = <dynamic>[];
    _at++;
    if (_next() == 0x5D) {
      _at++;
      return list;
    }
    while (true) {
      final value = _value(depth);
      if (_gaveUp) {
        return null;
      }
      list.add(value);
      final byte = _next();
      _at++;
      if (byte == 0x5D) {
        return list;
      }
      if (byte != 0x2C) {
        return _giveUp();
      }
    }
  }

  /// An integer of up to 18 digits, or a decimal fraction of up to 15: all
  /// its digits are then a whole number a double holds, and so is the power
  /// of ten it is divided by, so the division rounds as it should.
  num? _number(int first) {
    final bytes = _bytes;
    final length = bytes.length;
    var at = _at;
    final isNegative = first == 0x2D;
    if (isNegative) {
      at++;
    }
    final start = at;
    var value = 0;
    while (at < length) {
      final digit = bytes[at] ^ 0x30;
      if (digit > 9) {
        break;
      }
      value = value * 10 + digit;
      if (++at - start > 18) {
        return _giveUp();
      }
    }
    var digits = at - start;
    if (digits == 0 || digits > 1 && bytes[start] == 0x30) {
      return _giveUp();
    }
    if (at == length || bytes[at] != 0x2E) {
      if (at < length && bytes[at] | 0x20 == 0x65) {
        return _giveUp();
      }
      _at = at;
      return isNegative ? -value : value;
    }
    final point = at++;
    while (at < length) {
      final digit = bytes[at] ^ 0x30;
      if (digit > 9) {
        break;
      }
      value = value * 10 + digit;
      at++;
      digits++;
    }
    final places = at - point - 1;
    if (places == 0 || digits > 15 || at < length && bytes[at] | 0x20 == 0x65) {
      return _giveUp();
    }
    _at = at;
    final whole = value.toDouble();
    return (isNegative ? -whole : whole) / _powers[places];
  }

  static const List<double> _powers = [
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, //
    1e13, 1e14, 1e15,
  ];

  /// The text whose opening quote is at [_at].
  String? _string({bool isKey = false}) {
    final bytes = _bytes;
    final start = _at + 1;
    var isAscii = true;
    var hash = 0;
    for (var at = start; at < bytes.length; at++) {
      final byte = bytes[at];
      if (byte == _quote) {
        _at = at + 1;
        return !isAscii
            ? _decoded(start, at)
            : isKey && at - start <= _longestKey
            ? _key(start, at, hash)
            : String.fromCharCodes(bytes, start, at);
      }
      if (byte == _backslash) {
        return _escaped(start, at);
      }
      if (byte < 0x20) {
        return _giveUp();
      }
      if (byte >= 0x80) {
        isAscii = false;
      }
      hash = (hash * 31 + byte) & 0x3FFFFFFF;
    }
    return _giveUp();
  }

  /// The same few keys come with every request. As many as [_keys] has
  /// places are kept, whatever clients send, and none that is long.
  static final List<String> _keys = List.filled(256, '');
  static const int _longestKey = 32;

  String _key(int start, int end, int hash) {
    final bytes = _bytes;
    final place = (hash ^ (hash >> 8)) & 0xFF;
    final kept = _keys[place];
    if (kept.length == end - start) {
      var i = 0;
      while (i < kept.length && kept.codeUnitAt(i) == bytes[start + i]) {
        i++;
      }
      if (i == kept.length) {
        return kept;
      }
    }
    return _keys[place] = String.fromCharCodes(bytes, start, end);
  }

  /// The text from [start] to [end], in which nothing is escaped.
  String? _decoded(int start, int end) {
    if (end - start >= 3 &&
        _bytes[start] == 0xEF &&
        _bytes[start + 1] == 0xBB &&
        _bytes[start + 2] == 0xBF) {
      // The decoder takes it for a byte order mark, and leaves it out.
      return _giveUp();
    }
    try {
      return const Utf8Decoder().convert(_bytes, start, end);
    } on FormatException {
      return _giveUp();
    }
  }

  /// The text from [start] on, whose first backslash is at [first].
  String? _escaped(int start, int first) {
    final bytes = _bytes;
    final out = StringBuffer();
    var from = start;
    var at = first;
    while (at < bytes.length) {
      final byte = bytes[at];
      if (byte < 0x20) {
        return _giveUp();
      }
      if (byte != _quote && byte != _backslash) {
        at++;
        continue;
      }
      if (at > from) {
        final part = _decoded(from, at);
        if (part == null) {
          return null;
        }
        out.write(part);
      }
      if (byte == _quote) {
        _at = at + 1;
        return out.toString();
      }
      if (++at == bytes.length) {
        break;
      }
      var unit = switch (bytes[at++]) {
        _quote => _quote,
        _backslash => _backslash,
        0x2F => 0x2F,
        0x62 => 0x08,
        0x66 => 0x0C,
        0x6E => 0x0A,
        0x72 => 0x0D,
        0x74 => 0x09,
        0x75 => -1,
        _ => -2,
      };
      if (unit == -1 && at + 4 <= bytes.length) {
        unit = 0;
        for (final end = at + 4; at < end; at++) {
          final digit = _hex(bytes[at]);
          if (digit < 0) {
            return _giveUp();
          }
          unit = unit << 4 | digit;
        }
      }
      if (unit < 0) {
        return _giveUp();
      }
      out.writeCharCode(unit);
      from = at;
    }
    return _giveUp();
  }

  static int _hex(int byte) {
    final digit = byte ^ 0x30;
    if (digit <= 9) {
      return digit;
    }
    final letter = byte | 0x20;
    return letter >= 0x61 && letter <= 0x66 ? letter - 0x57 : -1;
  }

  static const int _quote = 0x22;
  static const int _backslash = 0x5C;
}
