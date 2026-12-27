import 'dart:convert';

import 'package:meta/meta.dart';

import 'json_keys.dart';
import 'utf8_json.dart';

/// Decodes the UTF-8 JSON [bytes] of someone who is not trusted: the raw body
/// of a webhook, the inside of a token.
///
/// It gives what `jsonDecode(utf8.decode(bytes))` gives, and throws a
/// [FormatException] for what is no JSON. It throws one as well for an object
/// whose keys were chosen to want the same places in a [Map], which
/// `jsonDecode` would take very long to fill. No object has such keys by
/// chance.
///
/// The body that a `Request` decodes itself is looked at in the same way.
Object? decodeUntrustedJson(List<int> bytes) {
  if (jsonKeysCollide(bytes)) {
    throw const FormatException(_keysCollide);
  }
  return decodeUtf8Json(bytes);
}

/// [decodeUntrustedJson] for a [text], as of a message or a field.
Object? decodeUntrustedJsonText(String text) {
  if (jsonTextKeysCollide(text)) {
    throw const FormatException(_keysCollide);
  }
  return jsonDecode(text);
}

/// Whether [decodeUntrustedJsonText] refuses [text], where it is JSON, for the
/// keys of an object in it.
@internal
bool jsonTextKeysCollide(String text) =>
    hasRoomForManyKeys(text.length) &&
    _mayHoldKeys(text) &&
    jsonKeysCollide(_encoded(text));

/// Whether JSON in [text] begins as an object or a list does: no other value
/// has a key in it.
bool _mayHoldKeys(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit > 0x20) {
      return unit == 0x7B || unit == 0x5B;
    }
  }
  return false;
}

const String _keysCollide = 'JSON has an object whose keys collide.';

/// The bytes of a text that decodes to the same as [text].
///
/// UTF-8 has none for half of a surrogate pair, which the decoder of a text
/// takes as it is; JSON can write it as an escape.
List<int> _encoded(String text) {
  if (!_hasHalfPair(text)) {
    return utf8.encode(text);
  }
  final escaped = StringBuffer();
  for (final rune in text.runes) {
    if (_isHalf(rune)) {
      escaped.write('\\u${rune.toRadixString(16)}');
    } else {
      escaped.writeCharCode(rune);
    }
  }
  return utf8.encode(escaped.toString());
}

bool _hasHalfPair(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (_isHalf(unit)) {
      final isPair =
          unit < 0xDC00 &&
          i + 1 < text.length &&
          text.codeUnitAt(i + 1) & 0xFC00 == 0xDC00;
      if (!isPair) {
        return true;
      }
      i++;
    }
  }
  return false;
}

/// Whether the character [code] is a surrogate.
bool _isHalf(int code) => code & ~0x7FF == 0xD800;
