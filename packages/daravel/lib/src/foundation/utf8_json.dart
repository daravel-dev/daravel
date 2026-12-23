import 'dart:convert';
import 'dart:typed_data';

/// `jsonDecode(utf8.decode(bytes))`, read from the bytes with no text of the
/// whole in between. What the parser of bytes refuses goes to the text's,
/// so the value and the message of a [FormatException] are the same.
Object? decodeUtf8Json(List<int> bytes) {
  if (bytes is Uint8List) {
    try {
      return _decoder.convert(bytes);
    } on FormatException {
      // Below.
    }
  }
  return jsonDecode(utf8.decode(bytes));
}

final Converter<List<int>, Object?> _decoder = utf8.decoder.fuse(json.decoder);
