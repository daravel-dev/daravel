@Tags(['security'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'jwks_support.dart';

/// What an attacker can send to a [JwksVerifier], and what can go wrong
/// between it and the provider.
void main() {
  final uri = Uri.parse('https://issuer.example/jwks');
  late DateTime now;
  late int fetches;
  late List<Object?> served;
  late Map<String, String> headers;
  Future<ClientResponse> Function()? answer;

  setUp(() {
    now = testNow;
    fetches = 0;
    served = [rsaJwk()];
    headers = {'cache-control': 'max-age=3600'};
    answer = null;
  });

  JwksVerifier verifier({
    Set<String> issuers = const {'https://issuer.example'},
    String? audience = 'my-app',
    Duration maxStale = const Duration(days: 1),
    Duration refetchInterval = const Duration(minutes: 1),
    Duration fetchTimeout = const Duration(seconds: 10),
    List<String> requiredClaims = const ['exp'],
  }) => JwksVerifier(
    uri,
    issuers: issuers,
    audience: audience,
    requiredClaims: requiredClaims,
    maxStale: maxStale,
    refetchInterval: refetchInterval,
    fetchTimeout: fetchTimeout,
    clock: () => now,
    elapsed: () => now.difference(testNow),
    fetch: (_) async {
      fetches++;
      return await answer?.call() ??
          ClientResponse.fake({'keys': served}, headers: headers);
    },
  );

  test('the tokens of this file verify when nothing is wrong', () async {
    expect((await verifier().verify(tokenOf())).subject, 'user-1');
  });

  group('algorithm', () {
    test('HS256 with the public key as its secret, in any form', () async {
      final spki = [
        // SubjectPublicKeyInfo of an RSA key of 2048 bits and e = 65537.
        0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, //
        0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, //
        0x0f, 0x00, 0x30, 0x82, 0x01, 0x0a, 0x02, 0x82, 0x01, 0x01, 0x00, //
        ...decode64(rsaN), 0x02, 0x03, 0x01, 0x00, 0x01,
      ];
      final body = base64
          .encode(spki)
          .replaceAllMapped(RegExp('.{1,64}'), (line) => '${line[0]}\n');
      final pem = '-----BEGIN PUBLIC KEY-----\n$body-----END PUBLIC KEY-----\n';
      for (final secret in <List<int>>[
        decode64(rsaN),
        utf8.encode(rsaN),
        spki,
        utf8.encode(pem),
        utf8.encode(pem.trim()),
        utf8.encode(jsonEncode(rsaJwk())),
      ]) {
        final token = tokenOf(
          header: {'alg': 'HS256', 'kid': 'k1'},
          sign: (input) => crypto.Hmac(
            crypto.sha256,
            secret,
          ).convert(utf8.encode(input)).bytes,
        );
        await expectLater(verifier().verify(token), refused());
        // Also where a codec holds an HMAC key beside the RSA one.
        await expectLater(
          JwtCodec(
            keys: [
              HmacJwtKey.fromString('another secret of this application'),
              RsaJwtKey.fromJwk(rsaJwk()),
            ],
            clock: () => now,
          ).verify(token),
          refused(),
        );
      }
      expect(fetches, 0, reason: 'refused before a key is fetched');
    });

    test('none, in any case, with and without a signature', () async {
      for (final alg in ['none', 'None', 'NONE', 'nOnE', '', null, 7]) {
        for (final sign in [
          (String _) => <int>[],
          (String input) => rsaRaw(pkcs1(sha256(input))),
        ]) {
          await expectLater(
            verifier().verify(
              tokenOf(header: {'alg': ?alg, 'kid': 'k1'}, sign: sign),
            ),
            refused('Unsupported or missing alg header.'),
          );
        }
      }
      expect(fetches, 0);
    });

    test('a header alg other than that of the key named', () async {
      served = [
        rsaJwk(),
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
          v.verify(tokenOf(header: {'alg': alg, 'kid': kid})),
          refused('No key matches the token.'),
        );
      }
      for (final alg in ['RS384', 'RS512', 'PS256']) {
        await expectLater(
          v.verify(tokenOf(header: {'alg': alg, 'kid': 'k1'})),
          refused('Unsupported or missing alg header.'),
        );
      }
    });

    test('a symmetric key in the set is no key', () async {
      served = [
        {'kty': 'oct', 'k': encode64(utf8.encode('x' * 32)), 'kid': 'k1'},
      ];
      await expectLater(
        verifier().verify(
          tokenOf(
            header: {'alg': 'HS256', 'kid': 'k1'},
            sign: (input) => crypto.Hmac(
              crypto.sha256,
              utf8.encode('x' * 32),
            ).convert(utf8.encode(input)).bytes,
          ),
        ),
        refused(),
      );
    });
  });

  group('choice of the key', () {
    test('a token without kid verifies only against a single key', () async {
      final token = tokenOf(header: {'alg': 'RS256'});
      expect((await verifier().verify(token)).subject, 'user-1');

      served = [rsaJwk(), rsaJwk(kid: 'k2', n: otherModulus)];
      await expectLater(
        verifier().verify(token),
        refused('The token names none of several keys.'),
      );

      // Keys of another algorithm do not count.
      served = [
        rsaJwk(),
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
        verifier().verify(tokenOf(header: {'alg': 'RS256', 'kid': 'k9'})),
        refused('No key matches the token.'),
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
          verifier().verify(tokenOf(header: {'alg': 'RS256', 'kid': kid})),
          refused('Malformed token.'),
        );
      }
      expect(fetches, 0);
    });

    test('two keys under one kid are both tried, whatever the order', () async {
      final other = rsaJwk(n: otherModulus);
      for (final keys in [
        [rsaJwk(), other],
        [other, rsaJwk()],
      ]) {
        served = keys;
        expect((await verifier().verify(tokenOf())).subject, 'user-1');
      }
      // Neither made this one.
      await expectLater(
        verifier().verify(tokenOf(sign: (_) => rsaRaw(pkcs1(sha256('other'))))),
        refused('Invalid signature.'),
      );
    });

    test('keys the provider did not publish to verify RS256', () async {
      for (final jwk in [
        rsaJwk(extra: {'use': 'enc'}),
        rsaJwk(extra: {'use': 7}),
        rsaJwk(
          extra: {
            'key_ops': ['encrypt', 'wrapKey'],
          },
        ),
        rsaJwk(extra: {'key_ops': 'verify'}),
        rsaJwk(extra: {'alg': 'RS512'}),
        rsaJwk(extra: {'alg': 'PS256'}),
        rsaJwk(extra: {'alg': 'RSA-OAEP'}),
        rsaJwk(extra: {'alg': 'HS256'}),
        rsaJwk(extra: {'alg': 7}),
        rsaJwk(extra: {'kty': 'rsa'}),
      ]) {
        served = [jwk];
        await expectLater(
          verifier().verify(tokenOf()),
          refused('No key matches the token.'),
          reason: '$jwk',
        );
      }
    });

    test('a key or URL in the token header is ignored', () async {
      served = [rsaJwk(n: otherModulus)];
      final asked = <Uri>[];
      final v = JwksVerifier(
        uri,
        issuers: const {'https://issuer.example'},
        audience: 'my-app',
        clock: () => now,
        elapsed: () => now.difference(testNow),
        fetch: (url) async {
          asked.add(url);
          return ClientResponse.fake({'keys': served});
        },
      );
      for (final extra in [
        {'jwk': rsaJwk()},
        {'jku': 'https://evil.example/jwks'},
        {'x5u': 'https://evil.example/cert'},
        {
          'x5c': ['AAAA'],
        },
      ]) {
        await expectLater(
          v.verify(tokenOf(header: {'alg': 'RS256', 'kid': 'k1', ...extra})),
          refused('Invalid signature.'),
        );
      }
      expect(asked, [uri]);
    });

    test('a critical extension nobody here understands (crit)', () async {
      await expectLater(
        verifier().verify(
          tokenOf(
            header: {
              'alg': 'RS256',
              'kid': 'k1',
              'crit': ['b64'],
              'b64': false,
            },
          ),
        ),
        refused('Unsupported critical header.'),
      );
    });

    test('an unencoded payload (b64) is refused before any fetch', () async {
      final v = verifier();
      for (final b64 in <Object?>[false, 'false', 0, null]) {
        await expectLater(
          v.verify(
            tokenOf(header: {'alg': 'RS256', 'kid': 'made-up', 'b64': b64}),
          ),
          refused('Unsupported critical header.'),
          reason: '$b64',
        );
      }
      expect(fetches, 0);
      final encoded = tokenOf(
        header: {'alg': 'RS256', 'kid': 'k1', 'b64': true},
      );
      expect((await v.verify(encoded)).subject, 'user-1');
    });
  });

  group('RSA keys', () {
    RsaJwtKey key({BigInt? n, int exponent = 65537}) =>
        RsaJwtKey(modulus: n ?? modulus, exponent: BigInt.from(exponent));

    test('the bounds of the modulus', () {
      BigInt odd(int bits) => (BigInt.one << (bits - 1)) | BigInt.one;
      expect(key(n: odd(2048)).length, 256);
      expect(key(n: odd(8192)).length, 1024);
      for (final modulus in [
        odd(512),
        odd(1024),
        odd(2047),
        odd(8193),
        -odd(2048),
        BigInt.zero,
        modulus + BigInt.one, // even
      ]) {
        expect(() => key(n: modulus), throwsArgumentError);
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
        rsaJwk(e: 'AQ'),
        rsaJwk(e: 'Ag'),
        rsaJwk(e: 'Aw'),
        rsaJwk(e: 'AQAA'),
        rsaJwk(e: ''),
        rsaJwk(e: rsaN),
        rsaJwk(n: encode64(decode64(rsaN).sublist(0, 128))),
        rsaJwk(n: encode64(List.filled(300000, 0xff))),
        rsaJwk(n: ''),
      ]) {
        expect(
          JsonWebKeySet.fromJson({
            'keys': [jwk],
          }).keys,
          isEmpty,
        );
      }
      // A sign byte in front of n, which some providers write, is read.
      final padded = rsaJwk(n: encode64([0, ...decode64(rsaN)]));
      final read = JsonWebKeySet.fromJson({
        'keys': [padded],
      }).keys.single;
      expect((read as RsaJwtKey).modulus, modulus);
    });
  });

  group('signature', () {
    test('every padding but the one PKCS#1 v1.5 prescribes', () async {
      final v = verifier();
      List<int> right(String input) => pkcs1(sha256(input));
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
          ...digestInfo,
          ...sha256(input),
        ], []),
        'garbage before the hash': (input) => fill(
          [0, 1, ...List.filled(8, 0xff), 0],
          [...digestInfo, ...sha256(input)],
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
          ...sha256(input),
        ],
        'the bare hash': (input) => [
          0,
          1,
          ...List.filled(221, 0xff),
          0,
          ...sha256(input),
        ],
        'the hash of another token': (_) => pkcs1(sha256('other')),
        'only the hash, no padding': (input) => fill([], sha256(input)),
      };
      for (final MapEntry(key: name, value: encode) in forgeries.entries) {
        await expectLater(
          v.verify(tokenOf(sign: (input) => rsaRaw(encode(input)))),
          refused('Invalid signature.'),
          reason: name,
        );
      }
    });

    test('a number that is not under the modulus', () async {
      final v = verifier();
      // s + n is the same number to the key, so it verifies where s >= n is
      // not checked: a second signature for one token.
      for (var i = 0; ; i++) {
        final claims = claimsOf({'jti': '$i'});
        final good = tokenOf(claims: claims);
        final dot = good.lastIndexOf('.') + 1;
        final sum = integer(decode64(good.substring(dot))) + modulus;
        if (sum.bitLength > 2048) {
          continue; // does not fit in 256 bytes: another token
        }
        expect((await v.verify(good)).jti, '$i');
        await expectLater(
          v.verify(good.substring(0, dot) + encode64(octets(sum, 256))),
          refused('Invalid signature.'),
        );
        break;
      }
      for (final number in [
        BigInt.zero,
        BigInt.one,
        modulus - BigInt.one,
        modulus,
        (BigInt.one << 2048) - BigInt.one,
      ]) {
        await expectLater(
          v.verify(tokenOf(sign: (_) => octets(number, 256))),
          refused('Invalid signature.'),
        );
      }
    });

    test('a wrong length, zero bytes in front included', () async {
      final v = verifier();
      List<int> good(String input) => rsaRaw(pkcs1(sha256(input)));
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
          v.verify(tokenOf(sign: (input) => change(good(input)))),
          refused('Invalid signature.'),
        );
      }
    });
  });

  group('claims', () {
    Future<void> refuses(Map<String, Object?> claims, [String? message]) =>
        expectLater(
          verifier().verify(tokenOf(claims: claims)),
          refused(message),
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
        await refuses(claimsOf({'iss': iss}), 'Invalid issuer.');
      }
      await refuses(claimsOf()..remove('iss'), 'Invalid issuer.');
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
        await refuses(claimsOf({'aud': aud}), 'Invalid audience.');
      }
      await refuses(claimsOf()..remove('aud'), 'Invalid audience.');
      final several = claimsOf({
        'aud': ['other-app', 'my-app'],
      });
      expect(
        (await verifier().verify(tokenOf(claims: several))).subject,
        'user-1',
      );
    });

    test('times, with 30 seconds of leeway', () async {
      int s(int seconds) => secondsAt(Duration(seconds: seconds));
      expect(
        (await verifier().verify(
          tokenOf(
            claims: claimsOf({'exp': s(-29), 'nbf': s(29), 'iat': s(29)}),
          ),
        )).subject,
        'user-1',
      );
      await refuses(claimsOf({'exp': s(-30)}), 'Token has expired.');
      await refuses(claimsOf({'nbf': s(31)}), 'Token is not yet valid.');
      await refuses(
        claimsOf({'iat': s(31)}),
        'Token was issued in the future.',
      );
      for (final exp in <Object?>['4102444800', true, 1e300, null]) {
        await refuses(claimsOf({'exp': exp}));
      }
      await refuses(claimsOf()..remove('exp'));
    });

    test('a required sub is one that subject reads', () async {
      final v = verifier(requiredClaims: const ['exp', 'sub']);
      for (final sub in <Object?>[
        110169484474386276334.0, // an integer past 64 bits, as it is read
        7.5,
        7.0,
        true,
        ['user-1'],
        {'id': 'user-1'},
        null,
      ]) {
        final token = tokenOf(claims: claimsOf({'sub': sub}));
        await expectLater(
          v.verify(token),
          refused('The token has no [sub] claim.'),
          reason: '$sub',
        );
        // Not required, it is left to the caller.
        expect((await verifier().verify(token)).subject, isNull);
      }
      final number = tokenOf(claims: claimsOf({'sub': 7}));
      expect((await v.verify(number)).subject, '7');
      expect((await v.verify(tokenOf())).subject, 'user-1');
    });

    test('issuers and audience are a decision, not a default', () async {
      // Accepting any is possible, and has to be written.
      final token = tokenOf(claims: claimsOf({'iss': 'x', 'aud': 'y'}));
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
      final long = tokenOf(claims: claimsOf({'pad': 'x' * 100000}));
      for (final token in [long, '.' * 5000000, 'a' * 5000000]) {
        await expectLater(v.verify(token), refused('The token is too long.'));
      }
      expect(fetches, 0);
      // One as large as a request header allows still verifies.
      final large = tokenOf(claims: claimsOf({'groups': 'x' * 12000}));
      expect((await v.verify(large)).subject, 'user-1');
    });

    test('anything else is a JwtException, never another error', () async {
      final v = verifier();
      final good = tokenOf();
      final parts = good.split('.');
      final deep = encode64(utf8.encode('${'[' * 20000}${']' * 20000}'));
      for (final token in [
        '',
        '..',
        '...',
        good.replaceAll('.', ''),
        '$good.x',
        '!!.${parts[1]}.${parts[2]}',
        '${parts[0]}.!!.${parts[2]}',
        '${parts[0]}.${parts[1]}.!!',
        '${segment([1])}.${parts[1]}.${parts[2]}',
        '${segment(null)}.${parts[1]}.${parts[2]}',
        '${parts[0]}.${segment('text')}.${parts[2]}',
        '${encode64([0xff, 0xfe])}.${parts[1]}.${parts[2]}',
        '$deep.${parts[1]}.${parts[2]}',
        '${parts[0]}.$deep.${parts[2]}',
      ]) {
        await expectLater(v.verify(token), refused());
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

    test('unknown kids make it fetch 6 times a minute at most', () async {
      final v = verifier();
      await v.verify(tokenOf());
      for (var second = 0; second < 180; second++) {
        now = testNow.add(Duration(seconds: second));
        await Future.wait([
          for (var i = 0; i < 5; i++)
            expectLater(
              v.verify(
                tokenOf(
                  header: {'alg': 'RS256', 'kid': '$second-$i'},
                  sign: (_) => const [1],
                ),
              ),
              refused('No key matches the token.'),
            ),
        ]);
      }
      expect(fetches, 18, reason: 'at 0:00, 0:10 and so on to 2:50');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a provider that is down is asked every 5 seconds at most', () async {
      answer = () async => ClientResponse.fake('down', status: 503);
      final v = verifier();
      for (var second = 0; second < 12; second++) {
        now = testNow.add(Duration(seconds: second));
        await expectLater(
          v.verify(tokenOf()),
          refused(
            'The signing keys of https://issuer.example could not be loaded.',
          ),
        );
      }
      expect(fetches, 3, reason: 'at 0, 5 and 10 seconds');
      // And its first answer is taken, by the requests after the one that
      // asked, which does not wait.
      answer = null;
      now = testNow.add(const Duration(seconds: 15));
      await v.verify(tokenOf()).then<void>((_) {}, onError: (_) {});
      await pumpEventQueue();
      expect((await v.verify(tokenOf())).subject, 'user-1');
    });

    test('a token of a new key waits for the fetch under way', () async {
      final v = verifier();
      await v.verify(tokenOf());
      now = testNow.add(const Duration(minutes: 2));
      served = [rsaJwk(), rsaJwk(kid: 'k2')];
      final gate = Completer<void>();
      answer = () async {
        await gate.future;
        return ClientResponse.fake({'keys': served});
      };
      final token = tokenOf(header: {'alg': 'RS256', 'kid': 'k2'});
      final pending = [for (var i = 0; i < 5; i++) v.verify(token)];
      await pumpEventQueue();
      // Asked while the fetch the others started is still open.
      final late = v.verify(token);
      // A token of a key that is held does not wait.
      expect((await v.verify(tokenOf())).subject, 'user-1');
      gate.complete();
      for (final claims in await Future.wait([...pending, late])) {
        expect(claims.subject, 'user-1');
      }
      expect(fetches, 2);
    });

    test('a key the provider withdrew is refused after the refresh', () async {
      final v = verifier();
      await v.verify(tokenOf());
      served = [rsaJwk(kid: 'k2')];
      now = testNow.add(const Duration(minutes: 59));
      expect((await v.verify(tokenOf())).subject, 'user-1', reason: 'cached');
      now = testNow.add(const Duration(minutes: 60));
      await expectLater(
        v.verify(tokenOf()),
        refused('No key matches the token.'),
      );
      expect(
        (await v.verify(tokenOf(header: {'alg': 'RS256', 'kid': 'k2'})))
            .subject,
        'user-1',
      );
      expect(fetches, 2);
    });

    test(
      'a failed refresh keeps the keys, for maxStale and no longer',
      () async {
        final day = {'exp': secondsAt(const Duration(days: 9))};
        final token = tokenOf(claims: claimsOf(day));
        for (final broken in <Future<ClientResponse> Function()>[
          () async => throw const SocketException('no route'),
          () async => ClientResponse.fake('', status: 500),
          () async => ClientResponse.fake('<html>Maintenance</html>'),
          () async => ClientResponse.fake({'error': 'nope'}),
          () async => ClientResponse.fake(''),
          () async => ClientResponse.fake({
            'keys': [for (var i = 0; i < 101; i++) rsaJwk(kid: '$i')],
          }),
          () async => ClientResponse.fake('{"keys":[]}${' ' * 600000}'),
        ]) {
          now = testNow;
          answer = null;
          final v = verifier();
          await v.verify(token);
          answer = broken;
          now = testNow.add(const Duration(hours: 2));
          expect((await v.verify(token)).subject, 'user-1');
          now = testNow.add(const Duration(hours: 24, minutes: 59));
          expect((await v.verify(token)).subject, 'user-1');
          await pumpEventQueue();
          now = testNow.add(const Duration(hours: 25));
          await expectLater(
            v.verify(token),
            refused(
              'The signing keys of https://issuer.example could not be loaded.',
            ),
          );
        }
      },
    );

    test('while the refresh fails, requests do not wait for it', () async {
      final v = verifier();
      await v.verify(tokenOf());
      answer = () async => throw const SocketException('no route');
      now = testNow.add(const Duration(minutes: 61));
      final token = tokenOf(
        claims: claimsOf({'exp': secondsAt(const Duration(hours: 5))}),
      );
      await v.verify(token);
      // The next try hangs; the keys held answer meanwhile.
      final hangs = Completer<ClientResponse>();
      answer = () => hangs.future;
      now = testNow.add(const Duration(minutes: 63));
      expect((await v.verify(token)).subject, 'user-1');
      expect(fetches, 3);
      hangs.complete(
        ClientResponse.fake({
          'keys': [rsaJwk(kid: 'k2')],
        }),
      );
      await pumpEventQueue();
      await expectLater(v.verify(token), refused('No key matches the token.'));
    });

    test('a fetch that never answers ends after fetchTimeout', () async {
      expect(verifier().fetchTimeout, const Duration(seconds: 10));
      // Completes only through the timeout, however slow the machine is.
      answer = () => Completer<ClientResponse>().future;
      await expectLater(
        verifier(fetchTimeout: const Duration(milliseconds: 1))
            .verify(tokenOf()),
        throwsA(isA<JwtKeysUnavailableException>()),
      );
    });

    test('max-age is held between a minute and a day', () async {
      final far = {'exp': secondsAt(const Duration(days: 30))};
      final token = tokenOf(claims: claimsOf(far));
      for (final (value, lifetime) in [
        ('max-age=0', const Duration(minutes: 1)),
        ('no-store', const Duration(minutes: 1)),
        ('must-revalidate', const Duration(hours: 1)),
        ('public, MAX-AGE="7200"', const Duration(hours: 2)),
        ('s-maxage=99999, max-age=7200', const Duration(hours: 2)),
        ('max-age=99999999', const Duration(days: 1)),
        ('max-age=9223372036854775807', const Duration(days: 1)),
        ('max-age=${'9' * 40}', const Duration(days: 1)),
        ('max-age=-5', const Duration(minutes: 1)),
      ]) {
        headers = {'cache-control': value};
        now = testNow;
        final v = verifier();
        await v.verify(token);
        fetches = 0;
        now = testNow.add(lifetime - const Duration(seconds: 1));
        await v.verify(token);
        expect(fetches, 0, reason: value);
        now = testNow.add(lifetime);
        await v.verify(token);
        expect(fetches, 1, reason: value);
      }
    });
  });

  group('over HTTP', () {
    late Application app;
    late Records records;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .create();
      await app.boot();
      records = Records();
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
          fetchTimeout: const Duration(minutes: 1),
          clock: () => now,
          elapsed: () => now.difference(testNow),
        );

    test('a set is fetched and a token verified', () async {
      final server = await serve((r) {
        r.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'keys': served}))
          ..close();
      });
      final claims = await app.run(() => over(server).verify(tokenOf()));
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
              ).verify(tokenOf()),
            ),
            refused(),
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
        app.run(() => over(server).verify(tokenOf())),
        refused(),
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
      final secret = tokenOf(claims: claimsOf({'email': 'user@example.com'}));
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
          elapsed: () => now.difference(testNow),
        );
        try {
          await app.run(() => v.verify(secret));
        } on JwtException catch (error) {
          errors.add(error.message);
        }
      }
      expect(errors, hasLength(3));
      expect(records.messages, hasLength(3));
      expect(records.messages[0], contains('answered 500'));
      expect(records.messages[1], contains('not a JSON Web Key Set'));
      expect(records.messages[2], contains('the connection failed'));
      for (final text in [...errors, ...records.messages]) {
        expect(text, isNot(contains('hunter2')));
        expect(text, isNot(contains('body-secret')));
        expect(text, isNot(contains(secret.split('.')[1])));
        expect(text, contains('http://127.0.0.1:'));
      }
    });
  });
}
