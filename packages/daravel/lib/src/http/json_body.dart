import 'dart:convert';
import 'dart:typed_data';

/// The JSON value in the UTF-8 [bytes] of a request body.
///
/// Throws a [FormatException] for what is no JSON, and for a number outside
/// the double range (`1e309` decodes to Infinity): `numeric` would accept
/// it, and a response or a stored row holding one could no longer be
/// encoded as JSON (a lasting 500).
Object? decodeJsonBody(List<int> bytes) {
  // The parser reads the bytes as they are, with no text of the whole body
  // in between. What it refuses, the text says why, as it always did.
  if (bytes is Uint8List) {
    try {
      final value = _decoder.convert(bytes);
      if (_isFinite(value)) {
        return value;
      }
    } on FormatException {
      // Below.
    }
  }
  return jsonDecode(utf8.decode(bytes), reviver: _finiteNumbers);
}

final Converter<List<int>, Object?> _decoder = utf8.decoder.fuse(json.decoder);

/// Whether every number in [root] is finite. Without recursion: a body may
/// nest as deep as the application's limit allows.
bool _isFinite(Object? root) {
  List<Object>? open;
  Object? current = root;
  while (true) {
    final Iterable<Object?> values;
    switch (current) {
      case final Map<Object?, Object?> map:
        values = map.values;
      case final List<Object?> list:
        values = list;
      default:
        return current is! double || current.isFinite;
    }
    for (final value in values) {
      if (value is double) {
        if (!value.isFinite) {
          return false;
        }
      } else if (value is Map || value is List) {
        (open ??= []).add(value!);
      }
    }
    if (open == null || open.isEmpty) {
      return true;
    }
    current = open.removeLast();
  }
}

Object? _finiteNumbers(Object? key, Object? value) {
  if (value is double && !value.isFinite) {
    throw const FormatException('Number out of range');
  }
  return value;
}
