@Tags(['security'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What an attacker can send to a [JwksVerifier], and what can go wrong
/// between it and the provider. The key is RFC 7515 A.2's, whose private
/// exponent is published: every forgery here is one that only the check
/// under test stops.
const _nText =
    'ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddx'
    'HmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMs'
    'D1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSH'
    'SXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdV'
    'MTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8'
    'NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ';
const _dText =
    'Eq5xpGnNCivDflJsRQBXHx1hdR1k6Ulwe2JZD50LpXyWPEAeP88vLNO97I'
    'jlA7_GQ5sLKMgvfTeXZx9SE-7YwVol2NXOoAJe46sui395IW_GO-pWJ1O0'
    'BkTGoVEn2bKVRUCgu-GjBVaYLU6f3l9kJfFNS3E0QbVdxzubSu3Mkqzjkn'
    '439X0M_V51gfpRLI9JYanrC4D4qAdGcopV_0ZHHzQlBjudU2QvXt4ehNYT'
    'CBr6XCLQUShb1juUO1ZdiYoFaFQT5Tw8bGUl_x_jTj3ccPDVZFD9pIuhLh'
    'BOneufuBiB4cS98l2SR_RQyGWSeWjnczT0QU91p1DhOVRuOopznQ';

List<int> _decode(String text) => base64Url.decode(base64Url.normalize(text));
String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
String _segment(Object? json) => _encode(utf8.encode(jsonEncode(json)));

BigInt _integer(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

List<int> _octets(BigInt value, int length) {
  final out = Uint8List(length);
  var rest = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return out;
}

final BigInt _n = _integer(_decode(_nText));
final BigInt _d = _integer(_decode(_dText));

const _digestInfo = [
  0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
  0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
];

/// The private-key operation on an encoded message, right or wrong.
List<int> _raw(List<int> encoded) {
  expect(encoded, hasLength(256));
  return _octets(_integer(encoded).modPow(_d, _n), 256);
}

List<int> _pkcs1(List<int> hash) => [
  0x00,
  0x01,
  ...List.filled(256 - 3 - _digestInfo.length - hash.length, 0xff),
  0x00,
  ..._digestInfo,
  ...hash,
];

List<int> _sha256(String text) =>
    crypto.sha256.convert(utf8.encode(text)).bytes;

Map<String, Object?> _jwk({
  String? kid = 'k1',
  String n = _nText,
  String e = 'AQAB',
  Map<String, Object?> extra = const {},
}) => {'kty': 'RSA', 'n': n, 'e': e, 'kid': ?kid, ...extra};

final _now = DateTime.utc(2026, 12, 22, 6);
int _at(Duration offset) => _now.add(offset).millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _claims([Map<String, Object?> extra = const {}]) => {
  'iss': 'https://issuer.example',
  'aud': 'my-app',
  'sub': 'user-1',
  'iat': _at(Duration.zero),
  'exp': _at(const Duration(hours: 1)),
  ...extra,
};

/// A token whose signature is right for RS256, whatever its header says.
String _token({
  Map<String, Object?> header = const {'alg': 'RS256', 'kid': 'k1'},
  Map<String, Object?>? claims,
  List<int> Function(String input)? sign,
}) {
  final input = '${_segment(header)}.${_segment(claims ?? _claims())}';
  final signature = sign == null ? _raw(_pkcs1(_sha256(input))) : sign(input);
  return '$input.${_encode(signature)}';
}

Matcher _refused([String? message]) => throwsA(
  message == null
      ? isA<JwtException>()
      : isA<JwtException>().having((e) => e.message, 'message', message),
);

void main() {
  final uri = Uri.parse('https://issuer.example/jwks');
  late DateTime now;
  late int fetches;
  late List<Object?> served;
  late Map<String, String> headers;
  Future<ClientResponse> Function()? answer;

  setUp(() {
    now = _now;
    fetches = 0;
    served = [_jwk()];
    headers = {'cache-control': 'max-age=3600'};
    answer = null;
  });

  JwksVerifier verifier({
    Set<String> issuers = const {'https://issuer.example'},
    String? audience = 'my-app',
    Duration maxStale = const Duration(days: 1),
    Duration refetchInterval = const Duration(minutes: 1),
  }) => JwksVerifier(
    uri,
    issuers: issuers,
    audience: audience,
    maxStale: maxStale,
    refetchInterval: refetchInterval,
    clock: () => now,
    fetch: (_) async {
      fetches++;
      return await answer?.call() ??
          ClientResponse.fake({'keys': served}, headers: headers);
    },
  );

  test('the tokens of this file verify when nothing is wrong', () async {
    expect((await verifier().verify(_token())).subject, 'user-1');
  });

  group('algorithm', () {
    test('HS256 with the public key as its secret, in any form', () async {
      final spki = [
        // SubjectPublicKeyInfo of an RSA key of 2048 bits and e = 65537.
        0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, //
        0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, //
        0x0f, 0x00, 0x30, 0x82, 0x01, 0x0a, 0x02, 0x82, 0x01, 0x01, 0x00, //
        ..._decode(_nText), 0x02, 0x03, 0x01, 0x00, 0x01,
      ];
      final body = base64
          .encode(spki)
          .replaceAllMapped(RegExp('.{1,64}'), (line) => '${line[0]}\n');
      final pem = '-----BEGIN PUBLIC KEY-----\n$body-----END PUBLIC KEY-----\n';
      for (final secret in <List<int>>[
        _decode(_nText),
        utf8.encode(_nText),
        spki,
        utf8.encode(pem),
        utf8.encode(pem.trim()),
        utf8.encode(jsonEncode(_jwk())),
      ]) {
        final token = _token(
          header: {'alg': 'HS256', 'kid': 'k1'},
          sign: (input) => crypto.Hmac(
            crypto.sha256,
            secret,
          ).convert(utf8.encode(input)).bytes,
        );
        await expectLater(verifier().verify(token), _refused());
        // Also where a codec holds an HMAC key beside the RSA one.
        await expectLater(
          JwtCodec(
            keys: [
              HmacJwtKey.fromString('another secret of this application'),
              RsaJwtKey.fromJwk(_jwk()),
            ],
            clock: () => now,
          ).verify(token),
          _refused(),
        );
      }
      expect(fetches, 0, reason: 'refused before a key is fetched');
    });

    test('none, in any case, with and without a signature', () async {
      for (final alg in ['none', 'None', 'NONE', 'nOnE', '', null, 7]) {
        for (final sign in [
          (String _) => <int>[],
          (String input) => _raw(_pkcs1(_sha256(input))),
        ]) {
          await expectLater(
            verifier().verify(
              _token(header: {'alg': ?alg, 'kid': 'k1'}, sign: sign),
            ),
            _refused('Unsupported or missing alg header.'),
          );
        }
      }
      expect(fetches, 0);
    });

    test('a header alg other than that of the key named', () async {
      served = [
        _jwk(),
        {
          'kty': 'OKP',
          'crv': 'Ed25519',
          'x': '11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo',
          'kid': 'ed',
        },
      ];
      final v = verifier();
      for (final (alg, kid) in [
        ('EdDSA', 'k1'),
        ('ES256', 'k1'),
        ('RS256', 'ed'),
      ]) {
        await expectLater(
          v.verify(_token(header: {'alg': alg, 'kid': kid})),
          _refused('No key matches the token.'),
        );
      }
      for (final alg in ['RS384', 'RS512', 'PS256']) {
        await expectLater(
          v.verify(_token(header: {'alg': alg, 'kid': 'k1'})),
          _refused('Unsupported or missing alg header.'),
        );
      }
    });

    test('a symmetric key in the set is no key', () async {
      served = [
        {'kty': 'oct', 'k': _encode(utf8.encode('x' * 32)), 'kid': 'k1'},
      ];
      await expectLater(
        verifier().verify(
          _token(
            header: {'alg': 'HS256', 'kid': 'k1'},
            sign: (input) => crypto.Hmac(
              crypto.sha256,
              utf8.encode('x' * 32),
            ).convert(utf8.encode(input)).bytes,
          ),
        ),
        _refused(),
      );
    });
  });

  group('choice of the key', () {
    test('a token without kid verifies only against a single key', () async {
      final token = _token(header: {'alg': 'RS256'});
      expect((await verifier().verify(token)).subject, 'user-1');

      served = [_jwk(), _jwk(kid: 'k2', n: _otherModulus)];
      await expectLater(
        verifier().verify(token),
        _refused('The token names none of several keys.'),
      );

      // Keys of another algorithm do not count.
      served = [
        _jwk(),
        {
          'kty': 'OKP',
          'crv': 'Ed25519',
          'x': '11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo',
          'kid': 'ed',
        },
      ];
      expect((await verifier().verify(token)).subject, 'user-1');
    });

    test('an unknown kid is refused although the key would verify', () async {
      await expectLater(
        verifier().verify(_token(header: {'alg': 'RS256', 'kid': 'k9'})),
        _refused('No key matches the token.'),
      );
    });

    test('a kid that is not a string', () async {
      for (final kid in [
        7,
        ['k1'],
        {'k': 1},
        true,
      ]) {
        await expectLater(
          verifier().verify(_token(header: {'alg': 'RS256', 'kid': kid})),
          _refused('Malformed token.'),
        );
      }
      expect(fetches, 0);
    });

    test('two keys under one kid are both tried, whatever the order', () async {
      final other = _jwk(n: _otherModulus);
      for (final keys in [
        [_jwk(), other],
        [other, _jwk()],
      ]) {
        served = keys;
        expect((await verifier().verify(_token())).subject, 'user-1');
      }
      // Neither made this one.
      await expectLater(
        verifier().verify(_token(sign: (_) => _raw(_pkcs1(_sha256('other'))))),
        _refused('Invalid signature.'),
      );
    });

    test('keys the provider did not publish to verify RS256', () async {
      for (final jwk in [
        _jwk(extra: {'use': 'enc'}),
        _jwk(extra: {'use': 7}),
        _jwk(
          extra: {
            'key_ops': ['encrypt', 'wrapKey'],
          },
        ),
        _jwk(extra: {'key_ops': 'verify'}),
        _jwk(extra: {'alg': 'RS512'}),
        _jwk(extra: {'alg': 'PS256'}),
        _jwk(extra: {'alg': 'RSA-OAEP'}),
        _jwk(extra: {'alg': 'HS256'}),
        _jwk(extra: {'alg': 7}),
        _jwk(extra: {'kty': 'rsa'}),
      ]) {
        served = [jwk];
        await expectLater(
          verifier().verify(_token()),
          _refused('No key matches the token.'),
          reason: '$jwk',
        );
      }
    });

    test('a key or URL in the token header is ignored', () async {
      served = [_jwk(n: _otherModulus)];
      final asked = <Uri>[];
      final v = JwksVerifier(
        uri,
        issuers: const {'https://issuer.example'},
        audience: 'my-app',
        clock: () => now,
        fetch: (url) async {
          asked.add(url);
          return ClientResponse.fake({'keys': served});
        },
      );
      for (final extra in [
        {'jwk': _jwk()},
        {'jku': 'https://evil.example/jwks'},
        {'x5u': 'https://evil.example/cert'},
        {
          'x5c': ['AAAA'],
        },
      ]) {
        await expectLater(
          v.verify(_token(header: {'alg': 'RS256', 'kid': 'k1', ...extra})),
          _refused('Invalid signature.'),
        );
      }
      expect(asked, [uri]);
    });

    test('a critical extension nobody here understands (crit)', () async {
      await expectLater(
        verifier().verify(
          _token(
            header: {
              'alg': 'RS256',
              'kid': 'k1',
              'crit': ['b64'],
              'b64': false,
            },
          ),
        ),
        _refused('Unsupported critical header.'),
      );
    });
  });

  group('RSA keys', () {
    RsaJwtKey key({BigInt? modulus, int exponent = 65537}) =>
        RsaJwtKey(modulus: modulus ?? _n, exponent: BigInt.from(exponent));

    test('the bounds of the modulus', () {
      BigInt odd(int bits) => (BigInt.one << (bits - 1)) | BigInt.one;
      expect(key(modulus: odd(2048)).length, 256);
      expect(key(modulus: odd(8192)).length, 1024);
      for (final modulus in [
        odd(512),
        odd(1024),
        odd(2047),
        odd(8193),
        -odd(2048),
        BigInt.zero,
        _n + BigInt.one, // even
      ]) {
        expect(() => key(modulus: modulus), throwsArgumentError);
      }
    });

    test('the exponent: odd, from 65537 to under 2^32', () {
      expect(key(exponent: 65537).exponent.toInt(), 65537);
      expect(key(exponent: 0xffffffff).exponent.toInt(), 0xffffffff);
      for (final e in [-65537, 0, 1, 2, 3, 17, 65535, 65536, 65538, 1 << 32]) {
        expect(() => key(exponent: e), throwsArgumentError, reason: '$e');
      }
    });

    test('such a key in a set is skipped: no token verifies with it', () {
      // With e = 1 anybody can write a signature: it is the encoded message.
      for (final jwk in [
        _jwk(e: 'AQ'),
        _jwk(e: 'Ag'),
        _jwk(e: 'Aw'),
        _jwk(e: 'AQAA'),
        _jwk(e: ''),
        _jwk(e: _nText),
        _jwk(n: _encode(_decode(_nText).sublist(0, 128))),
        _jwk(n: _encode(List.filled(300000, 0xff))),
        _jwk(n: ''),
      ]) {
        expect(
          JsonWebKeySet.fromJson({
            'keys': [jwk],
          }).keys,
          isEmpty,
        );
      }
      // A sign byte in front of n, which some providers write, is read.
      final padded = _jwk(n: _encode([0, ..._decode(_nText)]));
      final read = JsonWebKeySet.fromJson({
        'keys': [padded],
      }).keys.single;
      expect((read as RsaJwtKey).modulus, _n);
    });
  });

  group('signature', () {
    test('every padding but the one PKCS#1 v1.5 prescribes', () async {
      final v = verifier();
      List<int> right(String input) => _pkcs1(_sha256(input));
      List<int> fill(List<int> front, List<int> back) => [
        ...front,
        ...List.filled(256 - front.length - back.length, 0x00),
        ...back,
      ];
      final forgeries = <String, List<int> Function(String input)>{
        // Bleichenbacher 2006: short padding, the rest free.
        'garbage after the hash': (input) => fill([
          0,
          1,
          ...List.filled(8, 0xff),
          0,
          ..._digestInfo,
          ..._sha256(input),
        ], []),
        'garbage before the hash': (input) => fill(
          [0, 1, ...List.filled(8, 0xff), 0],
          [..._digestInfo, ..._sha256(input)],
        ),
        'a byte of the padding changed': (input) => right(input)..[60] = 0xfe,
        'the last byte of the padding changed': (input) =>
            right(input)..[203] = 0x00,
        'block type 0': (input) => right(input)..[1] = 0x00,
        'block type 2': (input) => right(input)..[1] = 0x02,
        'no zero before the DigestInfo': (input) => right(input)..[204] = 0xff,
        'DigestInfo of another hash': (input) => right(input)..[219] = 0x03,
        'DigestInfo without NULL': (input) => [
          0,
          1,
          ...List.filled(204, 0xff),
          0,
          0x30, 0x2f, 0x30, 0x0b, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
          0x65, 0x03, 0x04, 0x02, 0x01, 0x04, 0x20,
          ..._sha256(input),
        ],
        'the bare hash': (input) => [
          0,
          1,
          ...List.filled(221, 0xff),
          0,
          ..._sha256(input),
        ],
        'the hash of another token': (_) => _pkcs1(_sha256('other')),
        'only the hash, no padding': (input) => fill([], _sha256(input)),
      };
      for (final MapEntry(key: name, value: encode) in forgeries.entries) {
        await expectLater(
          v.verify(_token(sign: (input) => _raw(encode(input)))),
          _refused('Invalid signature.'),
          reason: name,
        );
      }
    });

    test('a number that is not under the modulus', () async {
      final v = verifier();
      // s + n is the same number to the key, so it verifies where s >= n is
      // not checked: a second signature for one token.
      for (var i = 0; ; i++) {
        final claims = _claims({'jti': '$i'});
        final good = _token(claims: claims);
        final dot = good.lastIndexOf('.') + 1;
        final sum = _integer(_decode(good.substring(dot))) + _n;
        if (sum.bitLength > 2048) {
          continue; // does not fit in 256 bytes: another token
        }
        expect((await v.verify(good)).jti, '$i');
        await expectLater(
          v.verify(good.substring(0, dot) + _encode(_octets(sum, 256))),
          _refused('Invalid signature.'),
        );
        break;
      }
      for (final number in [
        BigInt.zero,
        BigInt.one,
        _n - BigInt.one,
        _n,
        (BigInt.one << 2048) - BigInt.one,
      ]) {
        await expectLater(
          v.verify(_token(sign: (_) => _octets(number, 256))),
          _refused('Invalid signature.'),
        );
      }
    });

    test('a wrong length, zero bytes in front included', () async {
      final v = verifier();
      List<int> good(String input) => _raw(_pkcs1(_sha256(input)));
      for (final change in <List<int> Function(List<int>)>[
        (s) => [0, ...s],
        (s) => [...s, 0],
        (s) => s.sublist(1),
        (s) => s.sublist(0, 255),
        (s) => [...s, ...s],
        (_) => [],
        (_) => List.filled(20000, 0xff),
      ]) {
        await expectLater(
          v.verify(_token(sign: (input) => change(good(input)))),
          _refused('Invalid signature.'),
        );
      }
    });
  });

  group('claims', () {
    Future<void> refuses(Map<String, Object?> claims, [String? message]) =>
        expectLater(
          verifier().verify(_token(claims: claims)),
          _refused(message),
          reason: '$claims',
        );

    test('issuer', () async {
      for (final iss in <Object?>[
        'https://evil.example',
        'https://issuer.example/',
        'https://issuer.example.evil.example',
        '',
        ['https://issuer.example'],
        7,
        null,
      ]) {
        await refuses(_claims({'iss': iss}), 'Invalid issuer.');
      }
      await refuses(_claims()..remove('iss'), 'Invalid issuer.');
    });

    test('audience', () async {
      for (final aud in <Object?>[
        'other-app',
        'my-app2',
        ['other-app'],
        <String>[],
        {'my-app': true},
        [
          ['my-app'],
        ],
        null,
      ]) {
        await refuses(_claims({'aud': aud}), 'Invalid audience.');
      }
      await refuses(_claims()..remove('aud'), 'Invalid audience.');
      final several = _claims({
        'aud': ['other-app', 'my-app'],
      });
      expect(
        (await verifier().verify(_token(claims: several))).subject,
        'user-1',
      );
    });

    test('times, with 30 seconds of leeway', () async {
      int s(int seconds) => _at(Duration(seconds: seconds));
      expect(
        (await verifier().verify(
          _token(claims: _claims({'exp': s(-29), 'nbf': s(29), 'iat': s(29)})),
        )).subject,
        'user-1',
      );
      await refuses(_claims({'exp': s(-30)}), 'Token has expired.');
      await refuses(_claims({'nbf': s(31)}), 'Token is not yet valid.');
      await refuses(_claims({'iat': s(31)}), 'Token was issued in the future.');
      for (final exp in <Object?>['4102444800', true, 1e300, null]) {
        await refuses(_claims({'exp': exp}));
      }
      await refuses(_claims()..remove('exp'));
    });

    test('issuers and audience are a decision, not a default', () async {
      // Accepting any is possible, and has to be written.
      final token = _token(claims: _claims({'iss': 'x', 'aud': 'y'}));
      final open = verifier(issuers: const {}, audience: null);
      expect((await open.verify(token)).subject, 'user-1');
      expect(() => verifier(audience: ''), throwsArgumentError);
      expect(() => JwksVerifier.firebase(''), throwsArgumentError);
      expect(() => JwksVerifier.google(''), throwsArgumentError);
    });
  });

  group('malformed tokens', () {
    test('a very long one is refused unread, and fetches nothing', () async {
      final v = verifier();
      final long = _token(claims: _claims({'pad': 'x' * 100000}));
      final watch = Stopwatch()..start();
      for (final token in [long, '.' * 5000000, 'a' * 5000000]) {
        await expectLater(v.verify(token), _refused('The token is too long.'));
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      expect(fetches, 0);
      // One as large as a request header allows still verifies.
      final large = _token(claims: _claims({'groups': 'x' * 12000}));
      expect((await v.verify(large)).subject, 'user-1');
    });

    test('anything else is a JwtException, never another error', () async {
      final v = verifier();
      final good = _token();
      final parts = good.split('.');
      final deep = _encode(utf8.encode('${'[' * 20000}${']' * 20000}'));
      for (final token in [
        '',
        '..',
        '...',
        good.replaceAll('.', ''),
        '$good.x',
        '!!.${parts[1]}.${parts[2]}',
        '${parts[0]}.!!.${parts[2]}',
        '${parts[0]}.${parts[1]}.!!',
        '${_segment([1])}.${parts[1]}.${parts[2]}',
        '${_segment(null)}.${parts[1]}.${parts[2]}',
        '${parts[0]}.${_segment('text')}.${parts[2]}',
        '${_encode([0xff, 0xfe])}.${parts[1]}.${parts[2]}',
        '$deep.${parts[1]}.${parts[2]}',
        '${parts[0]}.$deep.${parts[2]}',
      ]) {
        await expectLater(v.verify(token), _refused());
      }
    });
  });

  group('fetching the set', () {
    test('https only, unless http is allowed', () {
      JwksVerifier at(String url, {bool allowHttp = false}) => JwksVerifier(
        Uri.parse(url),
        issuers: const {'x'},
        audience: 'y',
        allowHttp: allowHttp,
      );
      for (final url in [
        'http://issuer.example/jwks',
        'http://localhost/jwks',
        'file:///etc/jwks.json',
        'ftp://issuer.example/jwks',
        'issuer.example/jwks',
        '/jwks',
        'https:///jwks',
        '',
      ]) {
        expect(() => at(url), throwsArgumentError, reason: url);
      }
      expect(() => at('file:///jwks', allowHttp: true), throwsArgumentError);
      expect(at('http://localhost/jwks', allowHttp: true).uri.port, 80);
      expect(
        () => at('http://user:hunter2@issuer.example/jwks?key=hunter2'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'text',
            isNot(contains('hunter2')),
          ),
        ),
      );
      expect(
        () => verifier(refetchInterval: Duration.zero),
        throwsArgumentError,
      );
    });

    test('unknown kids cannot make it fetch more than once a minute', () async {
      final v = verifier();
      await v.verify(_token());
      for (var second = 0; second < 180; second++) {
        now = _now.add(Duration(seconds: second));
        await Future.wait([
          for (var i = 0; i < 5; i++)
            expectLater(
              v.verify(
                _token(
                  header: {'alg': 'RS256', 'kid': '$second-$i'},
                  sign: (_) => const [1],
                ),
              ),
              _refused('No key matches the token.'),
            ),
        ]);
      }
      expect(fetches, 3, reason: 'at 0:00, 1:00 and 2:00');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a provider that is down is asked every 5 seconds at most', () async {
      answer = () async => ClientResponse.fake('down', status: 503);
      final v = verifier();
      for (var second = 0; second < 12; second++) {
        now = _now.add(Duration(seconds: second));
        await expectLater(
          v.verify(_token()),
          _refused(
            'The signing keys at https://issuer.example/jwks could not be '
            'loaded.',
          ),
        );
      }
      expect(fetches, 3, reason: 'at 0, 5 and 10 seconds');
      // And its first answer is taken.
      answer = null;
      now = _now.add(const Duration(seconds: 15));
      expect((await v.verify(_token())).subject, 'user-1');
    });

    test('a token of a new key waits for the fetch under way', () async {
      final v = verifier();
      await v.verify(_token());
      now = _now.add(const Duration(minutes: 2));
      served = [_jwk(), _jwk(kid: 'k2')];
      final gate = Completer<void>();
      answer = () async {
        await gate.future;
        return ClientResponse.fake({'keys': served});
      };
      final token = _token(header: {'alg': 'RS256', 'kid': 'k2'});
      final pending = [for (var i = 0; i < 5; i++) v.verify(token)];
      await pumpEventQueue();
      // Asked while the fetch the others started is still open.
      final late = v.verify(token);
      // A token of a key that is held does not wait.
      expect((await v.verify(_token())).subject, 'user-1');
      gate.complete();
      for (final claims in await Future.wait([...pending, late])) {
        expect(claims.subject, 'user-1');
      }
      expect(fetches, 2);
    });

    test('a key the provider withdrew is refused after the refresh', () async {
      final v = verifier();
      await v.verify(_token());
      served = [_jwk(kid: 'k2')];
      now = _now.add(const Duration(minutes: 59));
      expect((await v.verify(_token())).subject, 'user-1', reason: 'cached');
      now = _now.add(const Duration(minutes: 60));
      await expectLater(
        v.verify(_token()),
        _refused('No key matches the token.'),
      );
      expect(
        (await v.verify(_token(header: {'alg': 'RS256', 'kid': 'k2'}))).subject,
        'user-1',
      );
      expect(fetches, 2);
    });

    test(
      'a failed refresh keeps the keys, for maxStale and no longer',
      () async {
        final day = {'exp': _at(const Duration(days: 9))};
        final token = _token(claims: _claims(day));
        for (final broken in <Future<ClientResponse> Function()>[
          () async => throw const SocketException('no route'),
          () async => ClientResponse.fake('', status: 500),
          () async => ClientResponse.fake('<html>Maintenance</html>'),
          () async => ClientResponse.fake({'error': 'nope'}),
          () async => ClientResponse.fake(''),
          () async => ClientResponse.fake({
            'keys': [for (var i = 0; i < 101; i++) _jwk(kid: '$i')],
          }),
          () async => ClientResponse.fake('{"keys":[]}${' ' * 600000}'),
        ]) {
          now = _now;
          answer = null;
          final v = verifier();
          await v.verify(token);
          answer = broken;
          now = _now.add(const Duration(hours: 2));
          expect((await v.verify(token)).subject, 'user-1');
          now = _now.add(const Duration(hours: 25));
          expect((await v.verify(token)).subject, 'user-1');
          await pumpEventQueue();
          now = _now.add(const Duration(hours: 25, seconds: 1));
          await expectLater(
            v.verify(token),
            _refused(
              'The signing keys at https://issuer.example/jwks could not be '
              'loaded.',
            ),
          );
        }
      },
    );

    test('while the refresh fails, requests do not wait for it', () async {
      final v = verifier();
      await v.verify(_token());
      answer = () async => throw const SocketException('no route');
      now = _now.add(const Duration(minutes: 61));
      final token = _token(
        claims: _claims({'exp': _at(const Duration(hours: 5))}),
      );
      await v.verify(token);
      // The next try hangs; the keys held answer meanwhile.
      final hangs = Completer<ClientResponse>();
      answer = () => hangs.future;
      now = _now.add(const Duration(minutes: 63));
      expect((await v.verify(token)).subject, 'user-1');
      expect(fetches, 3);
      hangs.complete(
        ClientResponse.fake({
          'keys': [_jwk(kid: 'k2')],
        }),
      );
      await pumpEventQueue();
      await expectLater(v.verify(token), _refused('No key matches the token.'));
    });

    test('a fetch that never answers ends after 10 seconds', () async {
      answer = () => Completer<ClientResponse>().future;
      final waits = <Duration>[];
      await runZoned(
        () => expectLater(verifier().verify(_token()), _refused()),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, f) {
            waits.add(duration);
            return parent.createTimer(zone, Duration.zero, f);
          },
        ),
      );
      expect(waits, contains(const Duration(seconds: 10)));
    });

    test('max-age is held between a minute and a day', () async {
      final far = {'exp': _at(const Duration(days: 30))};
      final token = _token(claims: _claims(far));
      for (final (value, lifetime) in [
        ('max-age=0', const Duration(minutes: 1)),
        ('no-store', const Duration(hours: 1)),
        ('public, MAX-AGE="7200"', const Duration(hours: 2)),
        ('s-maxage=99999, max-age=7200', const Duration(hours: 2)),
        ('max-age=99999999', const Duration(days: 1)),
        ('max-age=9223372036854775807', const Duration(days: 1)),
        ('max-age=${'9' * 40}', const Duration(days: 1)),
        ('max-age=-5', const Duration(hours: 1)),
      ]) {
        headers = {'cache-control': value};
        now = _now;
        final v = verifier();
        await v.verify(token);
        fetches = 0;
        now = _now.add(lifetime - const Duration(seconds: 1));
        await v.verify(token);
        expect(fetches, 0, reason: value);
        now = _now.add(lifetime);
        await v.verify(token);
        expect(fetches, 1, reason: value);
      }
    });
  });

  group('over HTTP', () {
    late Application app;
    late _Records records;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .create();
      await app.boot();
      records = _Records();
      app.container.instance<Logger>(Logger(handlers: [records]));
    });
    tearDown(() => app.shutdown());

    Future<HttpServer> serve(void Function(HttpRequest request) handle) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen(handle);
      return server;
    }

    JwksVerifier over(HttpServer server, {String path = '/jwks'}) =>
        JwksVerifier(
          Uri.parse('http://127.0.0.1:${server.port}$path'),
          issuers: const {'https://issuer.example'},
          audience: 'my-app',
          allowHttp: true,
          clock: () => now,
        );

    test('a set is fetched and a token verified', () async {
      final server = await serve((r) {
        r.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'keys': served}))
          ..close();
      });
      final claims = await app.run(() => over(server).verify(_token()));
      expect(claims.subject, 'user-1');
      expect(records.messages, isEmpty);
    });

    test('a redirect is not followed, not even to the same host', () async {
      var reached = 0;
      final evil = await serve((r) {
        reached++;
        r.response
          ..write(jsonEncode({'keys': served}))
          ..close();
      });
      final server = await serve((r) {
        if (r.uri.path == '/keys') {
          reached++;
        }
        r.response
          ..statusCode = int.parse(r.uri.queryParameters['status']!)
          ..headers.set(
            'location',
            r.uri.queryParameters['to'] == 'same'
                ? '/keys'
                : 'http://127.0.0.1:${evil.port}/jwks',
          )
          ..close();
      });
      for (final status in [301, 302, 303, 307, 308]) {
        for (final to in ['same', 'other']) {
          await expectLater(
            app.run(
              () => over(
                server,
                path: '/jwks?status=$status&to=$to',
              ).verify(_token()),
            ),
            _refused(),
          );
          expect(records.messages.last, contains('answered $status'));
          expect(records.messages.last, contains('not followed'));
        }
      }
      expect(reached, 0);
    });

    test('a body without an end is cut off', () async {
      var sent = 0;
      final server = await serve((r) async {
        r.response.bufferOutput = false;
        final chunk = List.filled(64 * 1024, 0x20);
        try {
          for (var i = 0; i < 2000; i++) {
            r.response.add(chunk);
            await r.response.flush();
            sent++;
          }
          await r.response.close();
        } on Object {
          // The client closed the connection, as it should.
        }
      });
      await expectLater(
        app.run(() => over(server).verify(_token())),
        _refused(),
      );
      expect(records.messages.single, contains('larger than 524288 bytes'));
      // 512 KiB and what the sockets buffer, not the 32 MiB Http reads.
      expect(sent * 64, lessThan(16 * 1024));
    });

    test('what is logged names the cause and no secret', () async {
      final server = await serve((r) {
        r.response
          ..statusCode = r.uri.path == '/down' ? 500 : 200
          ..write('{"keys": "body-secret"}')
          ..close();
      });
      final closed = await serve((_) {});
      final closedPort = closed.port;
      await closed.close(force: true);
      final secret = _token(claims: _claims({'email': 'user@example.com'}));
      final errors = <String>[];
      for (final (port, path) in [
        (server.port, '/down'),
        (server.port, '/bad'),
        (closedPort, '/closed'),
      ]) {
        final v = JwksVerifier(
          Uri.parse(
            'http://user:hunter2@127.0.0.1:$port$path?code=hunter2#hunter2',
          ),
          issuers: const {'https://issuer.example'},
          audience: 'my-app',
          allowHttp: true,
          clock: () => now,
        );
        try {
          await app.run(() => v.verify(secret));
        } on JwtException catch (error) {
          errors.add(error.message);
        }
      }
      expect(errors, hasLength(3));
      expect(records.messages, hasLength(3));
      expect(records.messages[0], contains('/down could not be loaded'));
      expect(records.messages[0], contains('answered 500'));
      expect(records.messages[1], contains('not a JSON Web Key Set'));
      expect(records.messages[2], contains('Could not reach'));
      for (final text in [...errors, ...records.messages]) {
        expect(text, isNot(contains('hunter2')));
        expect(text, isNot(contains('body-secret')));
        expect(text, isNot(contains(secret.split('.')[1])));
        expect(text, contains('http://127.0.0.1:'));
      }
    });
  });
}

/// Another modulus of 2048 bits: that of the file's key plus two, which no
/// signature here is made for.
final String _otherModulus = _encode(_octets(_n + BigInt.two, 256));

final class _Records implements LogHandler {
  final List<String> messages = [];

  @override
  void handle(LogRecord record) => messages.add(record.message);

  @override
  Future<void> close() async {}
}
