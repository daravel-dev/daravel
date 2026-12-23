@Tags(['security'])
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../conformance/jwt_tymon_conformance_test.dart' as tymon;
import 'jwks_support.dart' as rsa;

/// One token has one spelling (RFC 7515 §2 and §3.1, RFC 7518 §3.1), and
/// what the issuers in use write is that spelling.
void main() {
  const secret = '0123456789abcdef0123456789abcdef';
  final codec = JwtCodec.hs256(secret);

  /// A token of the segments given as they are, with the right signature.
  String signed(
    String header,
    String payload, {
    String Function(String signature)? spell,
  }) {
    final mac = crypto.Hmac(
      crypto.sha256,
      utf8.encode(secret),
    ).convert(utf8.encode('$header.$payload')).bytes;
    final signature = rsa.encode64(mac);
    return '$header.$payload.${spell?.call(signature) ?? signature}';
  }

  /// It needs padding, and has both characters in which the alphabets differ.
  final header = rsa.segment({'alg': 'HS256', 'x': '~~~???>>>\u00bf\u00ff'});
  final malformed = throwsA(
    isA<JwtException>().having((e) => e.message, 'message', 'Malformed token.'),
  );

  group('base64url', () {
    // Three lengths, so that one segment would need each padding; the text
    // has both characters in which the alphabets differ.
    final payloads = [
      for (final pad in ['', 'x', 'xx'])
        rsa.segment({'sub': '1', 'n': '\u00bf\u00fb\u00ff~~~???>>>$pad'}),
    ];

    test('the test tokens need every padding and both characters', () {
      expect({for (final p in payloads) p.length % 4}, {0, 2, 3});
      expect(payloads.join(), allOf(contains('-'), contains('_')));
      expect(header.length % 4, isNot(0));
      expect(header, allOf(contains('-'), contains('_')));
    });

    test('padding is refused in every segment', () async {
      String padded(String s) => s.padRight((s.length + 3) ~/ 4 * 4, '=');
      var refused = 0;
      for (final payload in payloads) {
        expect((await codec.verify(signed(header, payload))).subject, '1');
        for (final token in {
          signed(padded(header), payload),
          signed(header, padded(payload)),
          signed(header, payload, spell: padded),
          signed(header, payload, spell: (s) => '$s%3D'),
        }..remove(signed(header, payload))) {
          refused++;
          await expectLater(codec.verify(token), malformed, reason: token);
          await expectLater(
            codec.verify(token, checkTimes: false),
            malformed,
            reason: token,
          );
        }
      }
      expect(refused, greaterThan(6));
    });

    test('the standard alphabet is refused in every segment', () async {
      String standard(String s) => s.replaceAll('-', '+').replaceAll('_', '/');
      for (final payload in payloads) {
        expect((await codec.verify(signed(header, payload))).subject, '1');
        for (final token in [
          signed(standard(header), payload),
          signed(header, standard(payload)),
        ]) {
          await expectLater(codec.verify(token), malformed, reason: token);
        }
      }
      // A signature with one of the two characters: one in some tries.
      for (var i = 0, found = 0; found < 3; i++) {
        final payload = rsa.segment({'sub': '$i'});
        final token = signed(header, payload);
        final other = signed(header, payload, spell: standard);
        if (other != token) {
          found++;
          expect((await codec.verify(token)).subject, '$i');
          await expectLater(codec.verify(other), malformed, reason: other);
        }
      }
    });

    test('decodeUnverified reads the same spelling only', () {
      final payload = payloads.firstWhere((p) => p.length % 4 != 0);
      expect(
        JwtCodec.decodeUnverified(signed(header, payload)).payload['sub'],
        '1',
      );
      for (final token in [
        signed(header, base64Url.normalize(payload)),
        signed(base64Url.normalize(header), payload),
      ]) {
        expect(() => JwtCodec.decodeUnverified(token), malformed);
      }
    });

    test('the keys of a set may still be padded', () {
      final key = RsaJwtKey.fromJwk({
        'kty': 'RSA',
        'n': base64Url.normalize(rsa.rsaN),
        'e': 'AQAB',
      });
      expect(key.modulus, rsa.modulus);
    });
  });

  test('alg is written exactly as registered', () async {
    final payload = rsa.segment({'sub': '1'});
    String withAlg(Object? alg) => signed(rsa.segment({'alg': alg}), payload);
    expect((await codec.verify(withAlg('HS256'))).subject, '1');
    for (final alg in ['hs256', 'Hs256', 'hS256', 'HS256 ', ' HS256', '']) {
      await expectLater(
        codec.verify(withAlg(alg)),
        throwsA(
          isA<JwtException>().having(
            (e) => e.message,
            'message',
            'Unsupported algorithm [$alg].',
          ),
        ),
      );
    }
    // The setting is not a token.
    for (final value in ['HS256', 'hs256', 'EdDSA', 'eddsa', 'es256']) {
      expect(
        JwtAlgorithm.parse(value).header.toLowerCase(),
        value.toLowerCase(),
      );
    }
  });

  test('exp, nbf or iat null is malformed, not absent', () async {
    for (final claim in ['exp', 'nbf', 'iat']) {
      final token = signed(header, rsa.segment({'sub': '1', claim: null}));
      for (final checkTimes in [true, false]) {
        await expectLater(
          codec.verify(token, checkTimes: checkTimes),
          throwsA(
            isA<JwtException>().having(
              (e) => e.message,
              'message',
              'The token [$claim] claim is not a number.',
            ),
          ),
        );
      }
    }
    // Left out, they are not checked, as before; so is any other null claim.
    final without = signed(header, rsa.segment({'sub': '1', 'name': null}));
    expect((await codec.verify(without)).subject, '1');
  });

  test('subject is a text or an integer id, and null for anything '
      'else', () async {
    Future<String?> subjectOf(String json) async => (await codec.verify(
      signed(header, rsa.encode64(utf8.encode('{"sub":$json}'))),
    )).subject;
    expect(await subjectOf('"user-1"'), 'user-1');
    expect(await subjectOf('7'), '7');
    expect(await subjectOf('-7'), '-7');
    expect(await subjectOf('9223372036854775807'), '9223372036854775807');
    for (final json in [
      // Past 64 bits a JSON number is read rounded: these two users would
      // be one.
      '110169484474386276334',
      '110169484474386276335',
      '7.5',
      '7.0',
      'true',
      '["7"]',
      '{"id":"7"}',
      'null',
    ]) {
      expect(await subjectOf(json), isNull, reason: json);
    }
  });

  test('a required sub is one that subject reads', () async {
    final strict = JwtCodec.hs256(secret, requiredClaims: ['sub']);
    String withSub(String json) =>
        signed(header, rsa.encode64(utf8.encode('{"sub":$json}')));
    // Required, so that `claims.subject!` is safe, and no query is made
    // with the null that finds the users who have no id of the provider.
    for (final json in [
      '110169484474386276334',
      '7.5',
      '7.0',
      'true',
      '["7"]',
      '{"id":"7"}',
      'null',
    ]) {
      for (final checkTimes in [true, false]) {
        await expectLater(
          strict.verify(withSub(json), checkTimes: checkTimes),
          rsa.refused('The token has no [sub] claim.'),
          reason: '$json, checkTimes: $checkTimes',
        );
      }
    }
    expect((await strict.verify(withSub('7'))).subject, '7');
    expect((await strict.verify(withSub('"user-1"'))).subject, 'user-1');
    // An empty text is there, as for any other claim.
    expect((await strict.verify(withSub('""'))).subject, '');
  });

  test('an aud list holds texts only', () async {
    final api = JwtCodec.hs256(secret, audience: 'api');
    String withAud(Object? aud) =>
        signed(header, rsa.segment({'sub': '1', 'aud': aud}));
    for (final aud in <Object?>[
      ['api', 7],
      [null, 'api'],
      ['api', true],
      [
        'api',
        ['other'],
      ],
      [
        {'id': 'x'},
        'api',
      ],
    ]) {
      await expectLater(
        api.verify(withAud(aud)),
        throwsA(
          isA<JwtException>().having(
            (e) => e.message,
            'message',
            'Invalid audience.',
          ),
        ),
        reason: '$aud',
      );
      // Not read where no audience is asked for.
      expect((await codec.verify(withAud(aud))).subject, '1');
    }
    for (final aud in <Object?>[
      'api',
      ['api'],
      ['other', 'api'],
    ]) {
      expect((await api.verify(withAud(aud))).subject, '1');
    }
  });

  group('tokens of the issuers in use verify', () {
    test('tymon/jwt-auth', () async {
      final claims = await JwtCodec(
        keys: [HmacJwtKey.fromString(tymon.secret)],
        clock: () =>
            DateTime.fromMillisecondsSinceEpoch(tymon.iat * 1000, isUtc: true),
      ).verify(tymon.tymonToken);
      expect(claims.subject, '7');
    });

    test('the header and claims firebase/php-jwt writes', () async {
      // JWT::encode: typ before alg, slashes not escaped, no padding.
      final claims = await codec.verify(
        signed(
          rsa.encode64(utf8.encode('{"typ":"JWT","alg":"HS256"}')),
          rsa.encode64(
            utf8.encode(
              '{"iss":"http://example.org","aud":"http://example.com",'
              '"iat":1356999524,"nbf":1357000000,"sub":"1"}',
            ),
          ),
        ),
      );
      expect(claims.issuer, 'http://example.org');
    });

    test('Firebase Authentication and Google Sign-In', () async {
      final firebase = JwksVerifier.firebase(
        'demo-app',
        fetch: (_) async => ClientResponse.fake({
          'keys': [rsa.rsaJwk()],
        }),
        clock: () => rsa.testNow,
      );
      final google = JwksVerifier.google(
        '123.apps.googleusercontent.com',
        fetch: (_) async => ClientResponse.fake({
          'keys': [rsa.rsaJwk()],
        }),
        clock: () => rsa.testNow,
      );
      const jwtHeader = {'alg': 'RS256', 'kid': 'k1', 'typ': 'JWT'};
      expect(
        (await firebase.verify(
          rsa.tokenOf(
            header: jwtHeader,
            claims: {
              'name': 'Ana',
              'iss': 'https://securetoken.google.com/demo-app',
              'aud': 'demo-app',
              'auth_time': rsa.secondsAt(const Duration(minutes: -5)),
              'user_id': 'uid',
              'sub': 'uid',
              'iat': rsa.secondsAt(const Duration(minutes: -5)),
              'exp': rsa.secondsAt(const Duration(minutes: 55)),
              'email': 'ana@example.com',
              'email_verified': false,
              'firebase': {
                'identities': {
                  'email': ['ana@example.com'],
                },
                'sign_in_provider': 'password',
              },
            },
          ),
        )).subject,
        'uid',
      );
      expect(
        (await google.verify(
          rsa.tokenOf(
            header: jwtHeader,
            claims: {
              'iss': 'https://accounts.google.com',
              'azp': '123.apps.googleusercontent.com',
              'aud': '123.apps.googleusercontent.com',
              'sub': '110169484474386276334',
              'email': 'ana@example.com',
              'email_verified': true,
              'nonce': 'n',
              'iat': rsa.secondsAt(Duration.zero),
              'exp': rsa.secondsAt(const Duration(hours: 1)),
            },
          ),
        )).subject,
        '110169484474386276334',
      );
    });

    test('its own, with every algorithm it signs with', () async {
      for (final key in [
        HmacJwtKey.fromString(secret),
        await Ed25519JwtKey.generate(kid: 'ed'),
        Es256JwtKey.fromJwk(const {
          'kty': 'EC',
          'crv': 'P-256',
          'x': 'f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU',
          'y': 'x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0',
          'd': 'jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9LI',
        }),
      ]) {
        final own = JwtCodec(keys: [key], audience: 'api', issuer: 'me');
        for (final name in ['', 'x', 'xx', '\u00bf\u00fb\u00ff~~~???>>>']) {
          final token = await own.sign({'sub': '1', 'name': name});
          expect((await own.verify(token))['name'], name);
        }
      }
    });
  });
}
