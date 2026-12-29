import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:collection/collection.dart';

/// A PHP object read by [phpUnserialize] (`O:8:"stdClass":1:{...}`): its
/// class name and properties, kept so the value can be written back
/// unchanged by [phpSerialize]. Daravel code does not create these.
final class PhpObject {
  /// A PHP object of [className] with [properties].
  const PhpObject(this.className, this.properties);

  /// The PHP class name.
  final String className;

  /// Property names as PHP wrote them: `name` for public, `\0*\0name` for
  /// protected and `\0Class\0name` for private.
  final Map<String, Object?> properties;

  @override
  bool operator ==(Object other) =>
      other is PhpObject &&
      other.className == className &&
      const DeepCollectionEquality().equals(other.properties, properties);

  @override
  int get hashCode => Object.hash(className, properties.length);

  @override
  String toString() => 'PhpObject($className, $properties)';
}

/// A case of a PHP enum read by [phpUnserialize] (`E:11:"Suit:Hearts";`), kept
/// so the value can be written back unchanged by [phpSerialize]. PHP writes
/// the name of the case, not the value that a backed enum gives it.
final class PhpEnum {
  /// The case [caseName] of [className].
  const PhpEnum(this.className, this.caseName);

  /// The PHP class name of the enum.
  final String className;

  /// The name of the case.
  final String caseName;

  @override
  bool operator ==(Object other) =>
      other is PhpEnum &&
      other.className == className &&
      other.caseName == caseName;

  @override
  int get hashCode => Object.hash(className, caseName);

  @override
  String toString() => 'PhpEnum($className::$caseName)';
}

/// The deepest nesting of arrays and objects [phpSerialize] writes and
/// [phpUnserialize] reads: 1024 levels, twice the depth of the JSON input
/// the framework accepts by default (`HTTP_JSON_MAX_DEPTH`, 512), so a
/// value built from request input and wrapped by application code is
/// written and read. A value nested deeper is refused with the error each
/// has for a value it does not handle ([ArgumentError], [FormatException]).
///
/// PHP's own default is 4096 (`unserialize_max_depth`): a value a PHP
/// application wrote with 1025 to 4096 levels is not read here. The levels
/// are counted as PHP counts them, except in two places: an empty array is
/// a level here and none in PHP, and an array standing where a key is
/// expected is opened, and counted, before the key is refused, while PHP
/// refuses it at its head.
const int phpSerializeMaxDepth = 1024;

/// PHP `serialize()` of [value]: `null`, `bool`, `int`, `double`, `String`,
/// `List` (an array with keys 0..n-1), `Map` (an array; a key that is a
/// canonical decimal integer becomes an integer key, as PHP does),
/// [PhpObject] and [PhpEnum]. Strings count UTF-8 bytes. Anything else throws
/// [ArgumentError], as does a value whose lists, maps and objects nest
/// deeper than [phpSerializeMaxDepth] levels, and one in which a list, map
/// or object holds itself (the error says which of the two; a list, map or
/// object that holds itself only through more than [phpSerializeMaxDepth]
/// others is refused as nested too deep). What holds what is told by
/// identity, never by `==`. A value that appears several times without
/// holding itself is written each time.
String phpSerialize(Object? value) {
  final out = StringBuffer();
  _write(out, value);
  return out.toString();
}

/// Writes [root]. The arrays and objects being written are kept in a list,
/// innermost last.
void _write(StringBuffer out, Object? root) {
  final open = <_Writing>[];
  // The lists, maps and objects of [open] themselves, by identity.
  final inside = HashSet<Object>.identity();
  var value = root;
  while (true) {
    switch (value) {
      case null:
        out.write('N;');
      case bool():
        out.write(value ? 'b:1;' : 'b:0;');
      case int():
        out.write('i:$value;');
      case double():
        out
          ..write('d:')
          ..write(_double(value))
          ..write(';');
      case String():
        _writeString(out, value);
      case List():
        out.write('a:${value.length}:{');
        _open(open, inside, _Writing.list(value));
      case Map():
        out.write('a:${value.length}:{');
        _open(open, inside, _Writing.map(value));
      case PhpObject(:final className, :final properties):
        out.write('O:${_utf8Length(className)}:"$className":');
        out.write('${properties.length}:{');
        _open(open, inside, _Writing.object(value));
      case PhpEnum(:final className, :final caseName):
        final name = '$className:$caseName';
        out.write('E:${_utf8Length(name)}:"$name";');
      default:
        throw ArgumentError.value(
          value,
          'value',
          'cannot be PHP-serialized (${value.runtimeType}); convert it to a '
              'map, list, string, number, bool or null first',
        );
    }
    // What is written next: the value of the next entry of the innermost
    // array or object. One without an entry left is closed.
    while (true) {
      if (open.isEmpty) {
        return;
      }
      final innermost = open.last;
      if (innermost.moveNext(out)) {
        value = innermost.value;
        break;
      }
      out.write('}');
      inside.remove(open.removeLast().source);
    }
  }
}

void _open(List<_Writing> open, Set<Object> inside, _Writing level) {
  // Already one of the lists, maps or objects it is inside: it holds
  // itself, and writing it would never end.
  if (!inside.add(level.source)) {
    throw ArgumentError(
      'The value cannot be PHP-serialized: a list, map or object in it '
      'holds itself',
    );
  }
  if (open.length >= phpSerializeMaxDepth) {
    throw ArgumentError(
      'The value cannot be PHP-serialized: its lists, maps and objects nest '
      'deeper than $phpSerializeMaxDepth levels',
    );
  }
  open.add(level);
}

/// An array or object being written: the entries it has left.
final class _Writing {
  _Writing.list(List<Object?> this._list)
    : source = _list,
      _entries = null,
      _object = false;

  _Writing.map(Map<Object?, Object?> map)
    : source = map,
      _list = null,
      _entries = map.entries.iterator,
      _object = false;

  _Writing.object(PhpObject object)
    : source = object,
      _list = null,
      _entries = object.properties.entries.iterator,
      _object = true;

  /// The list, map or [PhpObject] being written.
  final Object source;

  final List<Object?>? _list;
  final Iterator<MapEntry<Object?, Object?>>? _entries;

  /// Whether the keys are property names (always strings) or array keys.
  final bool _object;
  int _index = 0;

  /// The value of the entry whose key [moveNext] wrote.
  Object? value;

  /// Writes the key of the next entry and holds its [value]; false when no
  /// entry is left.
  bool moveNext(StringBuffer out) {
    final list = _list;
    if (list != null) {
      if (_index >= list.length) {
        return false;
      }
      out.write('i:$_index;');
      value = list[_index++];
      return true;
    }
    final entries = _entries!;
    if (!entries.moveNext()) {
      return false;
    }
    final entry = entries.current;
    if (_object) {
      _writeString(out, entry.key as String);
    } else {
      _writeKey(out, entry.key);
    }
    value = entry.value;
    return true;
  }
}

void _writeKey(StringBuffer out, Object? key) {
  switch (key) {
    case int():
      out.write('i:$key;');
    case String() when _isCanonicalInt(key):
      out.write('i:$key;');
    case String():
      _writeString(out, key);
    case bool():
      out.write('i:${key ? 1 : 0};');
    case null:
      out.write('s:0:"";');
    default:
      throw ArgumentError.value(key, 'key', 'PHP array keys are int or string');
  }
}

/// `"0"`, `"42"`, `"-7"`: what PHP turns into an integer key (not `"007"`
/// or `"1.0"`).
final RegExp _canonicalInt = RegExp(r'^(0|-?[1-9]\d{0,18})$');

/// Most keys are names: their first character says no, without the pattern.
bool _isCanonicalInt(String key) =>
    key.isNotEmpty &&
    key.codeUnitAt(0) <= 0x39 &&
    _canonicalInt.hasMatch(key) &&
    // More digits than an int holds stay a string: `i:` of them is not read.
    int.tryParse(key) != null;

void _writeString(StringBuffer out, String value) {
  out
    ..write('s:')
    ..write(_utf8Length(value))
    ..write(':"')
    ..write(value)
    ..write('";');
}

/// How many bytes [value] has as UTF-8.
int _utf8Length(String value) {
  final units = value.length;
  for (var i = 0; i < units; i++) {
    if (value.codeUnitAt(i) >= 0x80) {
      return utf8.encode(value).length;
    }
  }
  return units;
}

/// `serialize_precision = -1`: the shortest text that reads back as the
/// same double, integral values without a fraction (`d:1;`).
String _double(double value) {
  if (value.isNaN) {
    return 'NAN';
  }
  if (value.isInfinite) {
    return value.isNegative ? '-INF' : 'INF';
  }
  if (value == value.truncateToDouble() && value.abs() < 1e15) {
    final text = value.truncate().toString();
    return value.isNegative && value == 0 ? '-0' : text;
  }
  var text = value.toString();
  if (text.contains('e')) {
    // Dart: 1e+21 / 1.5e-7; PHP: 1.0E+21 / 1.5E-7.
    text = text.replaceFirst('e', 'E');
    if (!text.contains('.') && !text.contains('E-')) {
      text = text.replaceFirst('E', '.0E');
    }
  }
  return text;
}

/// PHP `unserialize()` of [data]: arrays whose keys are exactly 0..n-1 in
/// order become a `List`, other arrays a `Map<String, Object?>` (integer
/// keys as decimal strings), objects a [PhpObject], cases of an enum a
/// [PhpEnum], also a second one of the same case (`r:`). Other references
/// (`r:`, `R:`) and `Serializable` payloads (`C:`) throw [FormatException], as
/// does any malformed input (a length below zero or past the end of the
/// input among them) and a value whose arrays and objects nest deeper than
/// [phpSerializeMaxDepth] levels. It throws nothing else, whatever [data]
/// is.
Object? phpUnserialize(String data) {
  final reader = _Reader(data, utf8.encode(data));
  final value = reader.read();
  if (reader.offset != reader.bytes.length) {
    throw FormatException(
      'Trailing data after the serialized value',
      data,
      reader.offset,
    );
  }
  return value;
}

/// Whether [data] starts like a `serialize()` payload, so a reader can
/// tell it from JSON without parsing.
bool looksPhpSerialized(String data) =>
    data.length >= 2 &&
    switch (data[0]) {
      'N' => data == 'N;',
      'b' ||
      'i' ||
      'd' ||
      's' ||
      'a' ||
      'O' ||
      'E' ||
      'C' ||
      'r' ||
      'R' => data[1] == ':',
      _ => false,
    };

final class _Reader {
  _Reader(String data, this.bytes)
    : _ascii = data.length == bytes.length ? data : null;

  /// What is read, when each character of it is one byte of [bytes].
  final String? _ascii;
  final Uint8List bytes;
  int offset = 0;

  /// Reads one value. The arrays and objects being read are kept in a list,
  /// innermost last.
  Object? read() {
    final open = <_Reading>[];
    // The enum cases by their place among the values, which `r:` names.
    final enums = <int, PhpEnum>{};
    var place = 0;
    while (true) {
      Object? value;
      // False for an array or object that was just opened: its entries are
      // read before it is a value.
      var whole = true;
      final type = _next();
      if (open.isEmpty || open.last.takesValue) {
        place++;
      }
      switch (type) {
        case 0x4E: // N;
          _expect(0x3B);
        case 0x62: // b:1;
          _expect(0x3A);
          final digits = _digits();
          _expect(0x3B);
          value = digits != '0';
        case 0x69: // i:42;
          _expect(0x3A);
          final number = _shortInt();
          final digits = number == null ? _digits() : '';
          _expect(0x3B);
          value = number ?? int.parse(digits);
        case 0x64: // d:1.5;
          _expect(0x3A);
          final start = offset;
          while (offset < bytes.length && bytes[offset] != 0x3B) {
            offset++;
          }
          final text = ascii.decode(
            Uint8List.sublistView(bytes, start, offset),
          );
          _expect(0x3B);
          value = switch (text) {
            'NAN' => double.nan,
            'INF' => double.infinity,
            '-INF' => double.negativeInfinity,
            _ => double.parse(text),
          };
        case 0x73: // s:5:"hello";
          _expect(0x3A);
          final text = _string();
          _expect(0x3B);
          value = text;
        case 0x61: // a:2:{...}
          _expect(0x3A);
          final count = _int();
          _expect(0x3A);
          _expect(0x7B);
          _open(open, _Reading(count, null));
          whole = false;
        case 0x4F: // O:8:"stdClass":1:{s:1:"a";i:1;}
          _expect(0x3A);
          final className = _string();
          _expect(0x3A);
          final count = _int();
          _expect(0x3A);
          _expect(0x7B);
          _open(open, _Reading(count, className));
          whole = false;
        case 0x45: // E:11:"Suit:Hearts";
          _expect(0x3A);
          final start = offset;
          final name = _string();
          _expect(0x3B);
          final colon = name.indexOf(':');
          if (colon < 1 || colon == name.length - 1) {
            throw FormatException('Not a case of an enum', null, start);
          }
          value = enums[place] = PhpEnum(
            name.substring(0, colon),
            name.substring(colon + 1),
          );
        case 0x72 when enums.isNotEmpty: // r:2; of an enum case
          final start = offset - 1;
          _expect(0x3A);
          final first = enums[_int()];
          _expect(0x3B);
          if (first == null) {
            throw FormatException(
              'Unsupported serialized value "r:" '
              '(Serializable payload or reference)',
              null,
              start,
            );
          }
          value = first;
        case 0x43 || 0x72 || 0x52:
          throw FormatException(
            'Unsupported serialized value "${String.fromCharCode(type)}:" '
            '(Serializable payload or reference)',
            null,
            offset - 1,
          );
        default:
          throw FormatException('Not a PHP serialized value', null, offset - 1);
      }
      // A whole value is the next key or value of the innermost array or
      // object. One that has all its entries is closed, and is then a
      // whole value itself.
      while (true) {
        if (open.isEmpty) {
          return value;
        }
        final innermost = open.last;
        if (whole) {
          innermost.add(value, offset);
        }
        if (innermost.left > 0) {
          break;
        }
        _expect(0x7D);
        open.removeLast();
        value = innermost.build();
        whole = true;
      }
    }
  }

  void _open(List<_Reading> open, _Reading level) {
    if (open.length >= phpSerializeMaxDepth) {
      throw FormatException(
        'Arrays and objects nest deeper than $phpSerializeMaxDepth levels',
        null,
        offset,
      );
    }
    open.add(level);
  }

  int _next() {
    if (offset >= bytes.length) {
      throw FormatException('Unexpected end of serialized data', null, offset);
    }
    return bytes[offset++];
  }

  void _expect(int unit) {
    final actual = _next();
    if (actual != unit) {
      throw FormatException(
        'Expected "${String.fromCharCode(unit)}", found '
        '"${String.fromCharCode(actual)}"',
        null,
        offset - 1,
      );
    }
  }

  String _digits() {
    final start = offset;
    if (offset < bytes.length &&
        (bytes[offset] == 0x2D || bytes[offset] == 0x2B)) {
      offset++;
    }
    while (offset < bytes.length &&
        bytes[offset] >= 0x30 &&
        bytes[offset] <= 0x39) {
      offset++;
    }
    if (offset == start) {
      throw FormatException('Expected a number', null, offset);
    }
    return ascii.decode(Uint8List.sublistView(bytes, start, offset));
  }

  int _int() => _shortInt() ?? int.parse(_digits());

  /// The number at [offset] when it is digits that are sure to fit an int;
  /// null, and nothing read, for anything else (a sign too).
  int? _shortInt() {
    final start = offset;
    var at = start;
    var number = 0;
    while (at < bytes.length) {
      final digit = bytes[at] - 0x30;
      if (digit < 0 || digit > 9) {
        break;
      }
      number = number * 10 + digit;
      at++;
    }
    final digits = at - start;
    if (digits == 0 || digits > 18) {
      return null;
    }
    offset = at;
    return number;
  }

  /// `<len>:"<bytes>"`: the length counts bytes, so the content may hold
  /// any UTF-8 (or a `"`). A length below zero, or above what is left of
  /// the input, is not one.
  String _string() {
    final length = _int();
    _expect(0x3A);
    _expect(0x22);
    // Compared with what is left, so no sum of the two can wrap.
    if (length < 0 || length > bytes.length - offset) {
      throw FormatException('String runs past the end', null, offset);
    }
    final end = offset + length;
    final value =
        _ascii?.substring(offset, end) ??
        utf8.decode(Uint8List.sublistView(bytes, offset, end));
    offset += length;
    _expect(0x22);
    return value;
  }
}

/// An array or object being read: the entries it has, and how many are
/// left.
final class _Reading {
  _Reading(this.left, this.className)
    : _properties = className == null ? null : <String, Object?>{},
      _entries = className == null ? <(Object, Object?)>[] : null;

  /// The entries not read yet.
  int left;

  /// The class of an object; null for an array.
  final String? className;

  /// The properties of an object, in the map it is given: a name read
  /// twice keeps its place and takes the later value.
  final Map<String, Object?>? _properties;

  /// The entries of an array, kept as read until [build] knows whether
  /// they make a `List` or a `Map`.
  final List<(Object, Object?)>? _entries;
  Object? _key;

  /// Whether what comes next is a value, and not the key of one.
  bool get takesValue => _key != null;

  /// Takes the next whole value, read up to [offset]: the key of an entry
  /// (an int or a string in an array, a string in an object), then its
  /// value.
  void add(Object? value, int offset) {
    final key = _key;
    if (key != null) {
      final properties = _properties;
      if (properties != null) {
        properties[key as String] = value;
      } else {
        _entries!.add((key, value));
      }
      _key = null;
      left--;
    } else if (className != null && value is! String) {
      throw FormatException('Property name is not a string', null, offset);
    } else if (value is! int && value is! String) {
      throw FormatException('Array key is not int or string', null, offset);
    } else {
      _key = value;
    }
  }

  /// The value read: a [PhpObject], or for an array a `List` when its keys
  /// are exactly 0..n-1 in order and a `Map` otherwise (a key read twice
  /// keeps its place and takes the later value).
  Object? build() {
    final className = this.className;
    if (className != null) {
      return PhpObject(className, _properties!);
    }
    final entries = _entries!;
    var sequential = true;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].$1 != i) {
        sequential = false;
        break;
      }
    }
    if (sequential) {
      return [for (final (_, value) in entries) value];
    }
    return <String, Object?>{for (final (key, value) in entries) '$key': value};
  }
}
