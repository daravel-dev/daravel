import 'dart:io' show HttpDate;
import 'dart:typed_data';

import '../foundation/clock.dart';
import '../foundation/php.dart';
import 'headers.dart';

/// The most cookies of a request that are read, those that come again
/// counted: as many as PHP reads by default (`max_input_vars`). A browser
/// sends far fewer.
const int _mostCookies = 1000;

/// Parses the `Cookie` request headers into name/value pairs, the way PHP
/// fills `$_COOKIE`: values are URL-decoded (`+` is a space), the first
/// occurrence of a name wins, and what comes after the first 1000 is left.
Map<String, String> parseRequestCookies(Headers headers) {
  final cookies = <String, String>{};
  var read = 0;
  for (final line in headers.all('cookie')) {
    for (final part in line.split(';')) {
      final separator = part.indexOf('=');
      if (separator <= 0) {
        continue;
      }
      final name = part.substring(0, separator).trim();
      if (name.isEmpty) {
        continue;
      }
      if (++read > _mostCookies) {
        return cookies;
      }
      if (!cookies.containsKey(name)) {
        cookies[name] = _decode(part.substring(separator + 1).trim());
      }
    }
  }
  return cookies;
}

String _decode(String value) {
  final ascii = _decodeAscii(value);
  if (ascii != null) {
    return ascii;
  }
  try {
    return Uri.decodeQueryComponent(value);
  } on ArgumentError {
    return value;
  } on FormatException {
    return value;
  }
}

/// `Uri.decodeQueryComponent` of a [value] that is ASCII, before and after:
/// an encrypted cookie, a token. Null for any other, for that to read.
String? _decodeAscii(String value) {
  var changes = false;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit >= 0x80) {
      return null;
    }
    if (unit <= 0x2B && (unit == 0x25 || unit == 0x2B)) {
      changes = true;
    }
  }
  if (!changes) {
    return value;
  }
  final out = Uint8List(value.length);
  var at = 0;
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit == 0x25) {
      if (i + 2 >= value.length) {
        return null;
      }
      final high = _hexDigit(value.codeUnitAt(i + 1));
      final low = _hexDigit(value.codeUnitAt(i + 2));
      // Not an escape (-1), or a byte past ASCII.
      if (high < 0 || low < 0 || high > 7) {
        return null;
      }
      out[at++] = high << 4 | low;
      i += 2;
    } else {
      out[at++] = unit == 0x2B ? 0x20 : unit;
    }
  }
  return String.fromCharCodes(out, 0, at);
}

int _hexDigit(int unit) => switch (unit) {
  >= 0x30 && <= 0x39 => unit - 0x30,
  >= 0x41 && <= 0x46 => unit - 0x37,
  >= 0x61 && <= 0x66 => unit - 0x57,
  _ => -1,
};

final _LastDate _dates = _LastDate();

/// [HttpDate.format], which the cookies of a page ask for more than once
/// for the same second, and so do the pages of that second.
final class _LastDate {
  int? _second;
  String _text = '';

  String format(DateTime moment) {
    // Down, before 1970 too.
    final second = (moment.millisecondsSinceEpoch / 1000).floor();
    if (second != _second) {
      _text = HttpDate.format(moment);
      _second = second;
    }
    return _text;
  }
}

/// A `Set-Cookie` header value in the format Laravel sends (Symfony's
/// `Cookie::__toString`): the value is `rawurlencode`d, attributes are
/// lower case, and a lifetime adds both `expires` and `Max-Age`.
///
/// [maxAge] `null` makes a session cookie. [sameSite] is `lax`, `strict`,
/// `none` or `null` (no attribute). [partitioned] adds `partitioned`
/// (CHIPS) after it, as Symfony 7.4 writes it.
String formatSetCookie(
  String name,
  String value, {
  Duration? maxAge,
  String path = '/',
  String? domain,
  bool secure = false,
  bool httpOnly = true,
  String? sameSite = 'lax',
  bool partitioned = false,
}) {
  _checkName(name);
  final buffer = StringBuffer('$name=');
  if (value.isEmpty) {
    // Symfony writes an emptied cookie as a deletion.
    final past = Clock.now().toUtc().subtract(
      const Duration(seconds: 31536001),
    );
    buffer.write('deleted; expires=${_dates.format(past)}; Max-Age=0');
  } else {
    buffer.write(phpRawUrlEncode(value));
    if (maxAge != null) {
      final seconds = maxAge.inSeconds < 0 ? 0 : maxAge.inSeconds;
      final expires = Clock.now().toUtc().add(Duration(seconds: seconds));
      buffer.write('; expires=${_dates.format(expires)}; Max-Age=$seconds');
    }
  }
  buffer.write('; path=$path');
  if (domain != null && domain.isNotEmpty) {
    buffer.write('; domain=$domain');
  }
  if (secure) {
    buffer.write('; secure');
  }
  if (httpOnly) {
    buffer.write('; httponly');
  }
  if (sameSite != null) {
    final lower = sameSite.toLowerCase();
    if (lower != 'lax' && lower != 'strict' && lower != 'none') {
      throw ArgumentError.value(sameSite, 'sameSite', 'lax, strict or none');
    }
    buffer.write('; samesite=$lower');
  }
  if (partitioned) {
    // CHIPS, written after SameSite as Symfony 7.4's Cookie::__toString.
    buffer.write('; partitioned');
  }
  return buffer.toString();
}

void _checkName(String name) {
  var valid = name.isNotEmpty;
  for (var i = 0; valid && i < name.length; i++) {
    valid = switch (name.codeUnitAt(i)) {
      // = , ; and white space.
      0x3D || 0x2C || 0x3B || 0x20 => false,
      >= 0x09 && <= 0x0D => false,
      _ => true,
    };
  }
  if (!valid) {
    throw ArgumentError.value(name, 'name', 'not a valid cookie name');
  }
}
