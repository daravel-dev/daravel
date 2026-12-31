import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// What [value] is, with the type of every part of it written out: a list
/// is `L[...]`, a map `M{...}`, an object `O<Class>{...}`, so a list and a
/// map with the keys "0", "1", ... differ, as an int and a double do.
String describe(Object? value) {
  final out = StringBuffer();
  // What is left to describe, last first: a value, or text to write as is.
  final todo = <(bool, Object?)>[(true, value)];
  while (todo.isNotEmpty) {
    final (isValue, item) = todo.removeLast();
    if (!isValue) {
      out.write(item);
      continue;
    }
    switch (item) {
      case null:
        out.write('null');
      case bool():
        out.write('bool:$item');
      case int():
        out.write('int:$item');
      case double():
        out.write('double:$item');
      case String():
        out.write('string(${item.length}):$item');
      case List<Object?>():
        out.write('L[');
        todo.add((false, ']'));
        for (final entry in item.reversed) {
          todo
            ..add((false, ','))
            ..add((true, entry));
        }
      case Map<Object?, Object?>():
        out.write('M{');
        todo.add((false, '}'));
        for (final entry in item.entries.toList().reversed) {
          todo
            ..add((false, ','))
            ..add((true, entry.value))
            ..add((false, '${entry.key.runtimeType}:${entry.key}=>'));
        }
      case PhpObject(:final className, :final properties):
        out.write('O<$className>{');
        todo.add((false, '}'));
        for (final entry in properties.entries.toList().reversed) {
          todo
            ..add((false, ','))
            ..add((true, entry.value))
            ..add((false, '${entry.key}=>'));
        }
      default:
        out.write('${item.runtimeType}?');
    }
  }
  return out.toString();
}

/// `serialize()` and `unserialize()` as plain recursive functions, with the
/// contract of `phpSerialize` and `phpUnserialize` for values nested a few
/// levels: the reference that the tests compare the two against.
String referenceSerialize(Object? value) {
  final out = StringBuffer();
  _write(out, value);
  return out.toString();
}

void _write(StringBuffer out, Object? value) {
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
      for (var i = 0; i < value.length; i++) {
        out.write('i:$i;');
        _write(out, value[i]);
      }
      out.write('}');
    case Map():
      out.write('a:${value.length}:{');
      for (final entry in value.entries) {
        _writeKey(out, entry.key);
        _write(out, entry.value);
      }
      out.write('}');
    case PhpObject(:final className, :final properties):
      out.write('O:${utf8.encode(className).length}:"$className":');
      out.write('${properties.length}:{');
      for (final entry in properties.entries) {
        _writeString(out, entry.key);
        _write(out, entry.value);
      }
      out.write('}');
    default:
      throw ArgumentError.value(
        value,
        'value',
        'cannot be PHP-serialized (${value.runtimeType}); convert it to a '
            'map, list, string, number, bool or null first',
      );
  }
}

void _writeKey(StringBuffer out, Object? key) {
  switch (key) {
    case int():
      out.write('i:$key;');
    case String() when _canonicalInt.hasMatch(key):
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

final RegExp _canonicalInt = RegExp(r'^(0|-?[1-9]\d{0,18})$');

void _writeString(StringBuffer out, String value) {
  out
    ..write('s:')
    ..write(utf8.encode(value).length)
    ..write(':"')
    ..write(value)
    ..write('";');
}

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
    text = text.replaceFirst('e', 'E');
    if (!text.contains('.') && !text.contains('E-')) {
      text = text.replaceFirst('E', '.0E');
    }
  }
  return text;
}

/// See [referenceSerialize].
Object? referenceUnserialize(String data) {
  final reader = _Reader(utf8.encode(data));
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

final class _Reader {
  _Reader(List<int> bytes) : bytes = Uint8List.fromList(bytes);

  final Uint8List bytes;
  int offset = 0;

  Object? read() {
    final type = _next();
    switch (type) {
      case 0x4E: // N;
        _expect(0x3B);
        return null;
      case 0x62: // b:1;
        _expect(0x3A);
        final value = _digits();
        _expect(0x3B);
        return value != '0';
      case 0x69: // i:42;
        _expect(0x3A);
        final value = _digits();
        _expect(0x3B);
        return int.parse(value);
      case 0x64: // d:1.5;
        _expect(0x3A);
        final start = offset;
        while (offset < bytes.length && bytes[offset] != 0x3B) {
          offset++;
        }
        final text = ascii.decode(bytes.sublist(start, offset));
        _expect(0x3B);
        return switch (text) {
          'NAN' => double.nan,
          'INF' => double.infinity,
          '-INF' => double.negativeInfinity,
          _ => double.parse(text),
        };
      case 0x73: // s:5:"hello";
        _expect(0x3A);
        final value = _string();
        _expect(0x3B);
        return value;
      case 0x61: // a:2:{...}
        _expect(0x3A);
        final count = int.parse(_digits());
        _expect(0x3A);
        _expect(0x7B);
        final entries = <(Object, Object?)>[];
        for (var i = 0; i < count; i++) {
          final key = read();
          if (key is! int && key is! String) {
            throw FormatException(
              'Array key is not int or string',
              null,
              offset,
            );
          }
          entries.add((key!, read()));
        }
        _expect(0x7D);
        return _array(entries);
      case 0x4F: // O:8:"stdClass":1:{s:1:"a";i:1;}
        _expect(0x3A);
        final className = _string();
        _expect(0x3A);
        final count = int.parse(_digits());
        _expect(0x3A);
        _expect(0x7B);
        final properties = <String, Object?>{};
        for (var i = 0; i < count; i++) {
          final key = read();
          if (key is! String) {
            throw FormatException(
              'Property name is not a string',
              null,
              offset,
            );
          }
          properties[key] = read();
        }
        _expect(0x7D);
        return PhpObject(className, properties);
      case 0x45:
        _expect(0x3A);
        final start = offset;
        final [className, ...rest] = _string().split(':');
        _expect(0x3B);
        if (className.isEmpty || rest.join(':').isEmpty) {
          throw FormatException('Not a case of an enum', null, start);
        }
        return PhpEnum(className, rest.join(':'));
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
  }

  Object? _array(List<(Object, Object?)> entries) {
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
    return ascii.decode(bytes.sublist(start, offset));
  }

  String _string() {
    final length = int.parse(_digits());
    _expect(0x3A);
    _expect(0x22);
    if (length < 0 || length > bytes.length - offset) {
      throw FormatException('String runs past the end', null, offset);
    }
    final value = utf8.decode(bytes.sublist(offset, offset + length));
    offset += length;
    _expect(0x22);
    return value;
  }
}
