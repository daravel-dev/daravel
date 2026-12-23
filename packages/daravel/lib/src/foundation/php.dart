import 'dart:convert';
import 'dart:typed_data';

import 'php_json_writer.dart';
import 'php_serialize.dart';

/// PHP's `rawurlencode`: every byte of the UTF-8 encoding except
/// `A-Z a-z 0-9 - _ . ~` becomes `%XX` (upper case).
String phpRawUrlEncode(String value) {
  var kept = 0;
  while (kept < value.length && _isUnreserved(value.codeUnitAt(kept))) {
    kept++;
  }
  if (kept == value.length) {
    return value;
  }
  final bytes = utf8.encode(value);
  var escapes = 0;
  for (final byte in bytes) {
    if (!_isUnreserved(byte)) {
      escapes++;
    }
  }
  final out = Uint8List(bytes.length + 2 * escapes);
  var at = 0;
  for (final byte in bytes) {
    if (_isUnreserved(byte)) {
      out[at++] = byte;
    } else {
      out[at] = 0x25;
      out[at + 1] = _upperHex.codeUnitAt(byte >> 4);
      out[at + 2] = _upperHex.codeUnitAt(byte & 0xf);
      at += 3;
    }
  }
  return String.fromCharCodes(out);
}

const String _upperHex = '0123456789ABCDEF';

/// `A-Z a-z 0-9 - _ . ~`.
bool _isUnreserved(int unit) =>
    (unit >= 0x61 && unit <= 0x7A) ||
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x30 && unit <= 0x39) ||
    unit == 0x2D ||
    unit == 0x2E ||
    unit == 0x5F ||
    unit == 0x7E;

/// Rewrites [json] (the output of `dart:convert`'s encoder) into the bytes
/// PHP's `json_encode()` writes with default flags: `/` becomes `\/` and
/// every non-ASCII UTF-16 unit `\uxxxx` (lower-case hex, surrogate pairs
/// as two escapes). Control characters and quotes are already escaped the
/// same way by both.
///
/// [escapeSlashes] `false` is `JSON_UNESCAPED_SLASHES` (Laravel's error
/// bodies): `/` stays as is, non-ASCII is still escaped.
///
/// With [emptyMapsAsArrays], an empty object `{}` becomes `[]`, as an
/// empty PHP array encodes; Dart maps stand for PHP arrays in a port.
///
/// One pass that copies unchanged runs as substrings, so the cost stays
/// close to the native encoder's (a per-character rewrite of a large
/// response costs several times more).
String phpJsonFromDart(
  String json, {
  bool emptyMapsAsArrays = false,
  bool escapeSlashes = true,
}) {
  StringBuffer? out;
  var start = 0;
  var inString = false;
  final length = json.length;
  for (var i = 0; i < length; i++) {
    final unit = json.codeUnitAt(i);
    if (inString) {
      if (unit == 0x5C) {
        // An escape: skip the escaped character (`\"`, `\\`, `\u`...).
        i++;
      } else if (unit == 0x22) {
        inString = false;
      } else if ((unit == 0x2F && escapeSlashes) || unit > 0x7F) {
        (out ??= StringBuffer())
          ..write(json.substring(start, i))
          ..write(
            unit == 0x2F
                ? r'\/'
                : '\\u${unit.toRadixString(16).padLeft(4, '0')}',
          );
        start = i + 1;
      }
    } else if (unit == 0x22) {
      inString = true;
    } else if (emptyMapsAsArrays &&
        unit == 0x7B &&
        i + 1 < length &&
        json.codeUnitAt(i + 1) == 0x7D) {
      (out ??= StringBuffer())
        ..write(json.substring(start, i))
        ..write('[]');
      i++;
      start = i + 1;
    }
  }
  if (out == null) {
    return json;
  }
  out.write(json.substring(start));
  return out.toString();
}

/// Writes the bytes of PHP's `json_encode()` for a Dart value in one pass:
/// the same output as `jsonEncode` followed by [phpJsonFromDart], without
/// the intermediate string and its rewrite (on a 1 MB response the rewrite
/// cost more than the encoding itself).
///
/// A double as `json_encode` writes it with `serialize_precision = -1` (the
/// default): `php_json_encode_double` (`ext/json/json_encoder.c` 92–105,
/// php-src `php-8.3.36`) calls `zend_gcvt(d, -1, '.', 'e', ...)`
/// (`Zend/zend_strtod.c` 4517–4612), which takes the shortest round-trip
/// digits (`zend_dtoa` mode 0, `ndigit` 17) and writes:
///
/// - E-style when the decimal point falls past 17 digits or before 3
///   leading zeros (`decpt > 17 || decpt < -3`): one digit, `.`, the rest
///   or `0`, then `e`, the sign, the exponent (`1.0e-5`, `1.0e+17`,
///   `1.234e-5`);
/// - otherwise plain digits, without a `.0` for a whole number (no
///   `JSON_PRESERVE_ZERO_FRACTION`): `0`, `-0`, `115`, `0.0001`.
///
/// The digits are Dart's shortest representation (the same round-trip
/// digits); only the layout is PHP's. [value] must be finite.
String phpJsonDouble(double value) {
  final negative = value.isNegative;
  final exponential = value.abs().toStringAsExponential(); // d.ddde±x
  final at = exponential.indexOf('e');
  final digits = exponential.substring(0, at).replaceFirst('.', '');
  // zend_dtoa's decpt: value = 0.<digits> * 10^decpt.
  var decpt = int.parse(exponential.substring(at + 1)) + 1;
  final out = StringBuffer(negative ? '-' : '');
  if (value == 0) {
    // zend_dtoa(0) is "0" with decpt 1: "0", or "-0" for -0.0.
    out.write('0');
  } else if (decpt > 17 || decpt < -3) {
    decpt -= 1;
    out
      ..write(digits[0])
      ..write('.')
      ..write(digits.length > 1 ? digits.substring(1) : '0')
      ..write('e')
      ..write(decpt < 0 ? '-' : '+')
      ..write(decpt.abs());
  } else if (decpt <= 0) {
    out
      ..write('0.')
      ..write('0' * -decpt)
      ..write(digits);
  } else if (digits.length <= decpt) {
    out
      ..write(digits)
      ..write('0' * (decpt - digits.length));
  } else {
    out
      ..write(digits.substring(0, decpt))
      ..write('.')
      ..write(digits.substring(decpt));
  }
  return out.toString();
}

/// Values: `null`, `bool`, `num` (finite), `String`, `List`, `Map` with
/// string keys and [PhpObject]; anything else goes through [toEncodable]
/// once, as `dart:convert` does, or throws [JsonUnsupportedObjectError].
/// A cycle throws [JsonCyclicError].
///
/// With [emptyMapsAsArrays] (the default), an empty map is `[]`, as an
/// empty PHP array encodes: Dart maps stand for PHP arrays in a port. A
/// [PhpObject] is always an object, so `PhpObject('stdClass', {})` is `{}`
/// like PHP's `(object) []`. [escapeSlashes] `false` is
/// `JSON_UNESCAPED_SLASHES`.
final class PhpJsonEncoder {
  /// An encoder writing JSON as PHP's `json_encode` does.
  const PhpJsonEncoder({
    this.toEncodable,
    this.emptyMapsAsArrays = true,
    this.escapeSlashes = true,
  });

  /// Converts a value the encoder does not know into one it does (a
  /// `DateTime` into a string, a model into a map). Applied once per value.
  final Object? Function(Object? nonEncodable)? toEncodable;

  /// Whether empty maps are written as `[]`, as PHP writes empty arrays.
  final bool emptyMapsAsArrays;

  /// Whether `/` is escaped as `\/`, as PHP does by default.
  final bool escapeSlashes;

  /// [value] as PHP would encode it.
  String convert(Object? value) => encodePhpJsonString(value, this);
}
