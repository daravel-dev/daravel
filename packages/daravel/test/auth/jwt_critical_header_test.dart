@Tags(['security'])
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// RFC 7515 §4.1.11: a token whose `crit` names an extension the verifier
/// does not process must be refused. Daravel processes none, and writes
/// none.
void main() {
  const secret = '0123456789abcdef0123456789abcdef';
  final codec = JwtCodec.hs256(secret);

  String signed(Map<String, Object?> header) {
    String part(Object json) =>
        base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
    final input =
        '${part({'alg': 'HS256', 'typ': 'JWT', ...header})}.'
        '${part({'sub': '1', 'exp': 4102444800})}';
    final mac = crypto.Hmac(
      crypto.sha256,
      utf8.encode(secret),
    ).convert(utf8.encode(input)).bytes;
    return '$input.${base64Url.encode(mac).replaceAll('=', '')}';
  }

  final refused = throwsA(
    isA<JwtException>().having(
      (e) => e.message,
      'message',
      'Unsupported critical header.',
    ),
  );

  test('any crit is refused, malformed ones too', () async {
    expect((await codec.verify(signed(const {}))).subject, '1');
    for (final crit in <Object?>[
      ['exp'],
      ['b64'],
      ['https://example.com/ext'],
      <Object?>[],
      [1],
      'exp',
      true,
      false,
      null,
    ]) {
      final token = signed({'crit': crit, 'exp': 1});
      for (final checkTimes in [true, false]) {
        await expectLater(
          codec.verify(token, checkTimes: checkTimes),
          refused,
          reason: '$crit',
        );
      }
      // Reading without verifying still shows it.
      final (:header, payload: _) = JwtCodec.decodeUnverified(token);
      expect(header.containsKey('crit'), isTrue);
      expect(header['crit'], crit);
    }
  });

  test('an unencoded payload is refused (b64, RFC 7797 §7)', () async {
    for (final b64 in <Object?>[false, 'false', 0, null]) {
      for (final checkTimes in [true, false]) {
        await expectLater(
          codec.verify(signed({'b64': b64}), checkTimes: checkTimes),
          refused,
          reason: '$b64',
        );
      }
    }
    expect((await codec.verify(signed({'b64': true}))).subject, '1');
  });
}
