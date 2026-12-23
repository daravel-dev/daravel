import 'dart:convert';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  final codec = JwtCodec(keys: [HmacJwtKey.fromString('k' * 32, kid: 'one')]);

  test('the header of one token is not the next one\'s to change', () async {
    final token = await codec.sign({'sub': '1'});
    final first = await codec.verify(token);
    expect(first.header['alg'], 'HS256');
    first.header['alg'] = 'none';
    first.header['crit'] = ['x'];
    final second = await codec.verify(token);
    expect(second.header['alg'], 'HS256');
    expect(second.header.containsKey('crit'), isFalse);
  });

  test(
    'a header that is refused stays refused, whatever came before',
    () async {
      final good = await codec.sign({'sub': '1'});
      final [_, payload, _] = good.split('.');
      // Signed with the right key: only the header can refuse it.
      String signed(String header) {
        final mac = Hmac(
          sha256,
          utf8.encode('k' * 32),
        ).convert(ascii.encode('$header.$payload')).bytes;
        return '$header.$payload.'
            '${base64Url.encode(mac).replaceAll('=', '')}';
      }

      String header(Object? value) =>
          base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
      final right = header({'alg': 'HS256', 'typ': 'JWT', 'kid': 'one'});
      expect((await codec.verify(signed(right))).subject, '1');
      for (final bad in [
        header({'alg': 'none', 'typ': 'JWT'}),
        header({'alg': 'HS256', 'typ': 'JWT', 'crit': <String>[]}),
        header({'alg': 'HS256', 'kid': 'two'}),
        header(['HS256']),
        '${good.split('.').first}=',
        '',
      ]) {
        for (var i = 0; i < 2; i++) {
          // Twice in a row, then behind a good one.
          for (var j = 0; j < 2; j++) {
            await expectLater(
              codec.verify(signed(bad)),
              throwsA(isA<JwtException>()),
              reason: bad,
            );
          }
          expect((await codec.verify(good)).subject, '1');
        }
      }
    },
  );
}
