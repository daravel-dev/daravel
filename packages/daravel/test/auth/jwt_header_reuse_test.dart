import 'dart:convert';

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
      final [_, payload, signature] = good.split('.');
      String header(Object? value) =>
          base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
      for (final bad in [
        header({'alg': 'none', 'typ': 'JWT'}),
        header({'alg': 'HS256', 'typ': 'JWT', 'crit': <String>[]}),
        header({'alg': 'HS256', 'kid': 'two'}),
        header(['HS256']),
        '${good.split('.').first}=',
        '',
      ]) {
        for (var i = 0; i < 2; i++) {
          await expectLater(
            codec.verify('$bad.$payload.$signature'),
            throwsA(isA<JwtException>()),
            reason: bad,
          );
          expect((await codec.verify(good)).subject, '1');
        }
      }
    },
  );
}
