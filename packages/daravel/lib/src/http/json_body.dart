import 'dart:convert';
import 'dart:typed_data';

import '../foundation/utf8_json.dart';
import 'json_reader.dart';

/// The JSON value in the UTF-8 [bytes] of a request body.
///
/// Throws a [FormatException] for what is no JSON, and for a number outside
/// the double range (`1e309` decodes to Infinity): `numeric` would accept
/// it, and a response or a stored row holding one could no longer be
/// encoded as JSON (a lasting 500).
Object? decodeJsonBody(List<int> bytes) {
  if (bytes is Uint8List) {
    final reader = JsonReader(bytes);
    final value = reader.read();
    if (!reader.gaveUp) {
      return value;
    }
  }
  if (!_mayOverflow(bytes)) {
    try {
      return decodeUtf8Json(bytes);
    } on FormatException {
      // Below, which names the first thing wrong with the body.
    }
  }
  return jsonDecode(utf8.decode(bytes), reviver: _finiteNumbers);
}

Object? _finiteNumbers(Object? key, Object? value) {
  if (value is double && !value.isFinite) {
    throw const FormatException('Number out of range');
  }
  return value;
}

/// Whether a number in [body] can be outside the double range: only one
/// with an exponent or with more than 308 digits. Asked of the bytes, not of
/// the decoded value, where a number whose key comes again is no longer
/// (`{"a":1e309,"a":1}`). A text that looks like one counts too.
bool _mayOverflow(List<int> body) {
  // Indexed through its own type, as in `jsonNesting`.
  final bytes = body is Uint8List ? body : Uint8List.fromList(body);
  var digits = 0;
  for (var i = 0; i < bytes.length; i++) {
    final byte = bytes[i];
    if (byte >= 0x30 && byte <= 0x39) {
      if (++digits > 308) {
        return true;
      }
    } else {
      // 'e' or 'E' right behind a digit.
      if (digits > 0 && (byte | 0x20) == 0x65) {
        return true;
      }
      digits = 0;
    }
  }
  return false;
}
