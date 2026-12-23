import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/http/cookies.dart';
import 'package:test/test.dart';

/// PHP's `rawurlencode`, a byte at a time.
String _raw(String value) => [
  for (final byte in utf8.encode(value))
    RegExp(r'^[A-Za-z0-9\-_.~]$').hasMatch(String.fromCharCode(byte))
        ? String.fromCharCode(byte)
        : '%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
].join();

String _decoded(String value) {
  try {
    return Uri.decodeQueryComponent(value);
  } on ArgumentError {
    return value;
  } on FormatException {
    return value;
  }
}

void main() {
  test('a cookie value is decoded as Uri.decodeQueryComponent does', () {
    final random = Random(6265);
    const parts = [
      'a', 'Z', '9', '+', '%', '%2', '%20', '%2B', '%2f', '%7F', '%00', //
      '%80', '%C3%A9', '%c3', '%zz', '%é', 'é', '€', '=', '/', '"', '~',
    ];
    final values = [
      for (final a in parts) ...[a, for (final b in parts) '$a$b'],
      for (var i = 0; i < 20000; i++)
        [
          for (var n = random.nextInt(9); n > 0; n--)
            parts[random.nextInt(parts.length)],
        ].join(),
    ];
    for (final value in values) {
      expect(parseRequestCookies(Headers({'cookie': 'c=$value'})), {
        'c': _decoded(value),
      }, reason: value);
    }
  });

  test('rawurlencode keeps the unreserved and escapes every other byte', () {
    for (var unit = 0; unit < 0x300; unit++) {
      final char = String.fromCharCode(unit);
      expect(phpRawUrlEncode(char), _raw(char));
      expect(phpRawUrlEncode('ab${char}c$char'), _raw('ab${char}c$char'));
    }
    expect(phpRawUrlEncode(''), '');
    expect(phpRawUrlEncode('😀/x'), '%F0%9F%98%80%2Fx');
  });

  test('the date of a cookie is that of its second, before 1970 too', () {
    addTearDown(Clock.restore);
    for (final milliseconds in [-1500, -1000, -500, -1, 0, 500, 999, 1000]) {
      final now = DateTime.fromMillisecondsSinceEpoch(
        milliseconds,
        isUtc: true,
      );
      Clock.travelTo(now);
      expect(
        formatSetCookie('a', 'v', maxAge: Duration.zero),
        contains('expires=${HttpDate.format(now)}'),
        reason: '$milliseconds',
      );
    }
  });

  test('a cookie name is refused for the characters PHP refuses', () {
    final refused = RegExp(r'[=,; \t\r\n\x0b\x0c]');
    for (var unit = 0; unit < 0x100; unit++) {
      final name = 'a${String.fromCharCode(unit)}b';
      Object? error;
      try {
        formatSetCookie(name, 'v');
      } on ArgumentError catch (thrown) {
        error = thrown;
      }
      expect(error != null, refused.hasMatch(name), reason: '$unit');
    }
    expect(() => formatSetCookie('', 'v'), throwsArgumentError);
  });
}
