import 'dart:convert';

import '../foundation/utf8_json.dart';

/// The JSON value in the UTF-8 [bytes] of a request body.
///
/// Throws a [FormatException] for what is no JSON, and for a number outside
/// the double range (`1e309` decodes to Infinity): `numeric` would accept
/// it, and a response or a stored row holding one could no longer be
/// encoded as JSON (a lasting 500).
Object? decodeJsonBody(List<int> bytes) {
  try {
    final value = decodeUtf8Json(bytes);
    if (_isFinite(value)) {
      return value;
    }
  } on FormatException {
    // Below, which names the first thing wrong with the body, the number or
    // the text.
  }
  return jsonDecode(utf8.decode(bytes), reviver: _finiteNumbers);
}

Object? _finiteNumbers(Object? key, Object? value) {
  if (value is double && !value.isFinite) {
    throw const FormatException('Number out of range');
  }
  return value;
}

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
