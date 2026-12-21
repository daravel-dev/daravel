import 'dart:convert';

/// `http_build_query(..., PHP_QUERY_RFC3986)`: `null` leaves a key out,
/// booleans are 1 and 0, and keys and values are encoded as PHP's
/// `rawurlencode`.
String encodePhpQuery(Map<String, Object?> values) {
  final pairs = <String>[];
  void add(String key, Object? value) {
    switch (value) {
      case null:
        return;
      case final Map<Object?, Object?> map:
        for (final MapEntry(key: child, :value) in map.entries) {
          add('$key[$child]', value);
        }
      case final List<Object?> list:
        for (final (index, item) in list.indexed) {
          add('$key[$index]', item);
        }
      case final bool flag:
        pairs.add('${_rawUrlEncode(key)}=${flag ? 1 : 0}');
      default:
        pairs.add('${_rawUrlEncode(key)}=${_rawUrlEncode('$value')}');
    }
  }

  values.forEach(add);
  return pairs.join('&');
}

/// PHP's `rawurlencode` (RFC 3986): every byte of the UTF-8 encoding but
/// `A-Z a-z 0-9 - _ . ~` as `%XX`. `Uri.encodeComponent` keeps
/// `! * ' ( )` as well.
String _rawUrlEncode(String text) {
  final out = StringBuffer();
  for (final byte in utf8.encode(text)) {
    if ((byte >= 0x41 && byte <= 0x5a) ||
        (byte >= 0x61 && byte <= 0x7a) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2d ||
        byte == 0x5f ||
        byte == 0x2e ||
        byte == 0x7e) {
      out.writeCharCode(byte);
    } else {
      out
        ..write('%')
        ..write(_hex[byte >> 4])
        ..write(_hex[byte & 0xf]);
    }
  }
  return out.toString();
}

const String _hex = '0123456789ABCDEF';
