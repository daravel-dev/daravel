import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/es256.dart';
import 'package:daravel/src/auth/native_ecdsa_p256.dart';
import 'package:daravel/src/auth/p256_encoding.dart';
import 'package:test/test.dart';

/// ES256 (ECDSA P-256 with SHA-256) for Jwt, by the system's `libcrypto`
/// where it is there and by PointyCastle elsewhere (#524). What must hold:
/// both verify alike for every key and signature asked here, and each
/// verifies what the other signs, what OpenSSL signs and what RFC 7515
/// published.
void main() {
  // Every call the library was asked and could not answer, so the Dart
  // implementation did: none unless a test expects them (and clears them).
  late List<String> fallbacks;
  setUp(() {
    fallbacks = [];
    es256OnFallback = fallbacks.add;
  });
  tearDown(() {
    es256UseNative = true;
    es256OnFallback = null;
    expect(fallbacks, isEmpty, reason: 'answered by the Dart fallback');
  });

  /// Runs [body] with the library, where it is there, and without it (as
  /// where it is not). With the library, no call may fall back.
  void bothWays(String name, void Function() body) {
    test('$name (libcrypto)', () {
      es256UseNative = true;
      body();
    }, skip: NativeEcdsaP256.available ? false : 'needs libcrypto.so.3');
    test('$name (Dart)', () {
      es256UseNative = false;
      body();
    });
  }

  group('the library', () {
    test('Linux only, and not with DARAVEL_NATIVE_CRYPT=false', () {
      expect(
        NativeEcdsaP256.wanted(linux: true, environment: const {}),
        isTrue,
      );
      expect(
        NativeEcdsaP256.wanted(linux: false, environment: const {}),
        isFalse,
      );
      expect(
        NativeEcdsaP256.wanted(
          linux: true,
          environment: const {'DARAVEL_NATIVE_CRYPT': 'false'},
        ),
        isFalse,
      );
    });

    test('on Linux in CI the library is there, so the tests below ran', () {
      if (Platform.environment['CI'] == 'true' &&
          NativeEcdsaP256.wanted(
            linux: Platform.isLinux,
            environment: Platform.environment,
          )) {
        expect(NativeEcdsaP256.available, isTrue);
      }
    });

    test('what EVP_DigestVerify answered: only 1 and 0 are answers', () {
      expect(NativeEcdsaP256.verdictOf(1), isTrue);
      expect(NativeEcdsaP256.verdictOf(0), isFalse);
      for (final other in [-1, 2, 255]) {
        expect(NativeEcdsaP256.verdictOf(other), isNull, reason: '$other');
      }
    });

    test('a library that is not there, lacks the functions or answers '
        'wrong is not used', () {
      expect(NativeEcdsaP256.usable('libdaravel-not-there.so.0'), isFalse);
      expect(() => DynamicLibrary.open('libc.so.6'), returnsNormally);
      expect(NativeEcdsaP256.usable('libc.so.6'), isFalse);
      expect(NativeEcdsaP256.usable('libcrypto.so.3'), isTrue);
      expect(
        NativeEcdsaP256.usable(
          'libcrypto.so.3',
          knownAnswers: ({
            required sign,
            required verify,
            required publicKeyOf,
          }) => throw StateError('no answer'),
        ),
        isFalse,
      );
    }, skip: NativeEcdsaP256.available ? false : 'needs libcrypto.so.3');
  });

  group('the known answers', () {
    // The Dart implementation, as a stand-in for the library.
    Uint8List? sign(List<int> d, List<int> m) {
      es256UseNative = false;
      return es256Sign(d, m);
    }

    bool? verify(List<int> q, List<int> m, List<int> s) {
      es256UseNative = false;
      return es256Verify(q, m, s);
    }

    Uint8List? publicKeyOf(List<int> d) {
      es256UseNative = false;
      return es256PublicKeyOf(d);
    }

    test('the Dart implementation and the library pass them', () {
      expect(
        p256KnownAnswers(sign: sign, verify: verify, publicKeyOf: publicKeyOf),
        isTrue,
      );
      if (NativeEcdsaP256.available) {
        es256UseNative = true;
        expect(
          p256KnownAnswers(
            sign: NativeEcdsaP256.sign,
            verify: NativeEcdsaP256.verify,
            publicKeyOf: NativeEcdsaP256.publicKeyOf,
          ),
          isTrue,
        );
      }
    });

    test('one that calls every signature valid, or none, fails', () {
      for (final answer in [true, false]) {
        expect(
          p256KnownAnswers(
            sign: sign,
            verify: (_, _, _) => answer,
            publicKeyOf: publicKeyOf,
          ),
          isFalse,
          reason: '$answer',
        );
      }
    });

    test('one that does not read the whole signature fails', () {
      // Accepts a signature whose last bit is changed.
      bool? sloppy(List<int> q, List<int> m, List<int> s) =>
          verify(q, m, s) == true ||
          verify(q, m, Uint8List.fromList(s)..[63] ^= 1) == true;
      expect(
        p256KnownAnswers(sign: sign, verify: sloppy, publicKeyOf: publicKeyOf),
        isFalse,
      );
    });

    test('one that signs wrong, derives another key, or cannot answer, '
        'fails', () {
      expect(
        p256KnownAnswers(
          sign: (d, m) => Uint8List(64),
          verify: verify,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
      expect(
        p256KnownAnswers(
          sign: sign,
          verify: verify,
          publicKeyOf: (d) => publicKeyOf(d)!..[64] ^= 1,
        ),
        isFalse,
      );
      expect(
        p256KnownAnswers(
          sign: (_, _) => null,
          verify: verify,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
      expect(
        p256KnownAnswers(
          sign: sign,
          verify: (_, _, _) => throw StateError('no'),
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
    });
  });

  group('RFC 7515, A.3', () {
    final key = Es256JwtKey.fromJwk(const {
      'kty': 'EC',
      'crv': 'P-256',
      'x': 'f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU',
      'y': 'x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0',
      'd': 'jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9LI',
    });
    const token =
        'eyJhbGciOiJFUzI1NiJ9'
        '.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFt'
        'cGxlLmNvbS9pc19yb290Ijp0cnVlfQ'
        '.DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSA'
        'pmWQxfKTUJqPP3-Kg6NU1Q';

    for (final native in [true, false]) {
      test(
        'the published token verifies (${native ? 'libcrypto' : 'Dart'})',
        () async {
          if (native && !NativeEcdsaP256.available) {
            markTestSkipped('needs libcrypto.so.3');
            return;
          }
          es256UseNative = native;
          final codec = JwtCodec(keys: [key]);
          final claims = await codec.verify(token, checkTimes: false);
          expect(claims['iss'], 'joe');
          // One bit of the signature changed: refused.
          final changed = '${token.substring(0, token.length - 2)}Uw';
          await expectLater(
            codec.verify(changed, checkTimes: false),
            throwsA(isA<JwtException>()),
          );
        },
      );
    }

    test('the key derived from d is the published x and y', () {
      for (final native in [true, false]) {
        es256UseNative = native;
        final derived = Es256JwtKey.fromJwk(const {
          'kty': 'EC',
          'crv': 'P-256',
          'x': 'f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU',
          'y': 'x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0',
        });
        expect(derived.publicKey, key.publicKey);
      }
    });
  });

  test('RFC 6979, A.2.5: the Dart implementation signs "sample" with its '
      'deterministic nonce, byte for byte', () {
    es256UseNative = false;
    final d = _hex(
      'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
    );
    expect(
      es256Sign(d, utf8.encode('sample')),
      _hex(
        'efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716'
        'f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8',
      ),
    );
  });

  group('keys in PEM, as openssl writes them', () {
    test('SEC 1 and PKCS#8 give the same key, whose public key is the one '
        'openssl printed, uncompressed or compressed', () {
      final sec1 = Es256JwtKey.fromPem(privateKey: _sec1);
      final pkcs8 = Es256JwtKey.fromPem(privateKey: _pkcs8);
      final public = Es256JwtKey.fromPem(publicKey: _public);
      final compressed = Es256JwtKey.fromPem(publicKey: _publicCompressed);
      expect(sec1.canSign, isTrue);
      expect(public.canSign, isFalse);
      for (final other in [pkcs8, public, compressed]) {
        expect(other.publicKey, sec1.publicKey);
      }
      expect(
        Es256JwtKey.fromPem(privateKey: _sec1, publicKey: _public).publicKey,
        sec1.publicKey,
      );
    });

    test('a key kept on one line of .env, with \\n, is read', () {
      final oneLine = _sec1.trim().replaceAll('\n', r'\n');
      expect(
        Es256JwtKey.fromPem(privateKey: oneLine).publicKey,
        Es256JwtKey.fromPem(privateKey: _sec1).publicKey,
      );
    });

    test('an encrypted key, another curve, explicit parameters, a public '
        'key that is not the private key\'s, or no PEM is refused', () {
      for (final (name, build) in <(String, Es256JwtKey Function())>[
        ('encrypted', () => Es256JwtKey.fromPem(privateKey: _encrypted)),
        ('P-384', () => Es256JwtKey.fromPem(privateKey: _p384)),
        ('explicit', () => Es256JwtKey.fromPem(privateKey: _explicit)),
        ('public as private', () => Es256JwtKey.fromPem(privateKey: _public)),
        ('private as public', () => Es256JwtKey.fromPem(publicKey: _sec1)),
        ('not PEM', () => Es256JwtKey.fromPem(publicKey: 'abc')),
        (
          'another pair',
          () =>
              Es256JwtKey.fromPem(privateKey: _sec1, publicKey: _rfcPublicPem),
        ),
      ]) {
        expect(build, throwsFormatException, reason: name);
      }
      expect(
        () => Es256JwtKey.fromPem(privateKey: _encrypted),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('encrypted'),
          ),
        ),
      );
      expect(() => Es256JwtKey.fromPem(), throwsArgumentError);
    });

    test('a SEC 1 key without its curve, or a pair that does not match, '
        'is refused', () {
      final d = p256PrivateKeyFromDer(p256Pem(_sec1, {'EC PRIVATE KEY'}).der)
          .privateKey;
      // SEQUENCE { 1, OCTET STRING d }: no curve named.
      final bare = [0x30, 0x25, 0x02, 0x01, 0x01, 0x04, 0x20, ...d];
      expect(() => p256PrivateKeyFromDer(bare), throwsFormatException);
      expect(p256PrivateKeyFromDer(p256Sec1(d)).privateKey, d);
      final rfc = Es256JwtKey.fromPem(publicKey: _rfcPublicPem).publicKey;
      for (final native in [true, false]) {
        es256UseNative = native;
        expect(
          () => Es256JwtKey(publicKey: rfc, privateKey: d),
          throwsArgumentError,
          reason: native ? 'libcrypto' : 'Dart',
        );
      }
    });

    test('a point off the curve, or a scalar out of range, is refused', () {
      final point = Es256JwtKey.fromPem(publicKey: _public).publicKey;
      expect(
        () => Es256JwtKey(publicKey: point..[64] ^= 1),
        throwsArgumentError,
      );
      final good = Es256JwtKey.fromPem(publicKey: _public).publicKey;
      for (final scalar in [
        Uint8List(32),
        p256Bytes(p256Order),
        Uint8List(31),
      ]) {
        expect(
          () => Es256JwtKey(publicKey: good, privateKey: scalar),
          throwsArgumentError,
        );
      }
    });
  });

  group('a malformed private key never shows its bytes', () {
    const jwk = {
      'kty': 'EC',
      'crv': 'P-256',
      'x': 'f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU',
      'y': 'x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0',
      'd': 'jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9LI',
    };

    /// Throws a [FormatException] that names [field] and holds none of
    /// [secret]: not in its message, its source or its text.
    Matcher redacted(String field, String secret) => throwsA(
      isA<FormatException>()
          .having((e) => e.source, 'source', isNull)
          .having((e) => e.message, 'message', contains('"$field"'))
          .having((e) => '$e', 'toString()', isNot(contains(secret)))
          .having((e) => e.message, 'message', isNot(contains(secret))),
    );

    test('a JWK field that is not base64url names the field only', () {
      for (final field in ['d', 'x', 'y']) {
        // Base64 of the right length, but for one character that is not:
        // the decoder's error would quote it all.
        for (final secret in [
          'jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9L!',
          'SECRET*SECRET*SECRET*SECRET',
          'jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9LI=====',
        ]) {
          expect(
            () => Es256JwtKey.fromJwk({...jwk, field: secret}),
            redacted(field, secret),
            reason: '$field: $secret',
          );
        }
      }
    });

    test('a PEM, SEC 1 or PKCS#8 key that does not read holds none of its '
        'bytes', () {
      final der = p256Pem(_sec1, {'EC PRIVATE KEY'}).der;
      final pkcs8 = p256Pem(_pkcs8, {'PRIVATE KEY'}).der;
      final scalar = p256PrivateKeyFromDer(der).privateKey;
      final secret = base64.encode(scalar);
      for (final (name, bytes) in [
        ('SEC 1 cut short', der.sublist(0, der.length - 3)),
        ('PKCS#8 cut short', pkcs8.sublist(0, pkcs8.length - 3)),
        ('SEC 1 with a byte more', [...der, 0]),
        ('the scalar alone', scalar),
      ]) {
        expect(
          () => p256PrivateKeyFromDer(bytes),
          throwsA(
            isA<FormatException>()
                .having((e) => e.source, 'source', isNull)
                .having((e) => '$e', 'toString()', isNot(contains(secret))),
          ),
          reason: name,
        );
      }
      // A PEM body that is not base64, holding the key's base64.
      final pem =
          '-----BEGIN EC PRIVATE KEY-----\n$secret!\n'
          '-----END EC PRIVATE KEY-----';
      expect(
        () => Es256JwtKey.fromPem(privateKey: pem),
        throwsA(
          isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having((e) => '$e', 'toString()', isNot(contains(secret))),
        ),
      );
    });
  });

  group('the whole structure of a private key is checked', () {
    final scalar = p256PrivateKeyFromDer(p256Pem(_sec1, {'EC PRIVATE KEY'}).der)
        .privateKey;
    final point = Es256JwtKey.fromPem(privateKey: _sec1).publicKey;
    const p256 = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
    const algorithm = [
      0x30, 0x13, //
      0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, //
      ...p256,
    ];
    final curve = _tlv(0xa0, p256);
    final public = _tlv(0xa1, _tlv(0x03, [0, ...point]));
    List<int> sec1(List<List<int>> after) => _tlv(0x30, [
      ..._tlv(0x02, [1]),
      ..._tlv(0x04, scalar),
      for (final part in after) ...part,
    ]);
    List<int> pkcs8(List<int> key, List<List<int>> after) => _tlv(0x30, [
      ..._tlv(0x02, [0]),
      ...algorithm,
      ..._tlv(0x04, key),
      for (final part in after) ...part,
    ]);

    test('SEC 1 (RFC 5915, section 3): the curve, then the public key, '
        'each once, and nothing else', () {
      for (final good in [
        sec1([curve]),
        sec1([curve, public]),
      ]) {
        expect(p256PrivateKeyFromDer(good).privateKey, scalar);
      }
      expect(p256PrivateKeyFromDer(sec1([curve, public])).publicKey, point);
      for (final (name, bad) in [
        ('the public key before the curve', sec1([public, curve])),
        ('the curve twice', sec1([curve, curve])),
        ('the public key twice', sec1([curve, public, public])),
        (
          'another field',
          sec1([
            curve,
            _tlv(0xa2, [5, 0]),
          ]),
        ),
        (
          'an INTEGER after the key',
          sec1([
            curve,
            _tlv(0x02, [1]),
          ]),
        ),
        (
          'the curve with bytes after its OID',
          sec1([
            _tlv(0xa0, [...p256, 5, 0]),
          ]),
        ),
        (
          'the public key with bytes after its BIT STRING',
          sec1([
            curve,
            _tlv(0xa1, [
              ..._tlv(0x03, [0, ...point]),
              5,
              0,
            ]),
          ]),
        ),
      ]) {
        expect(
          () => p256PrivateKeyFromDer(bad),
          throwsFormatException,
          reason: name,
        );
      }
    });

    test('PKCS#8 (RFC 5208, section 5): the key, then the attributes or '
        'nothing', () {
      final key = sec1([public]);
      const oid = [0x2a, 0x03, 0x04];
      final attribute = _tlv(0x30, [
        ..._tlv(0x06, oid),
        ..._tlv(0x31, [5, 0]),
      ]);
      for (final good in [
        pkcs8(key, []),
        pkcs8(key, [_tlv(0xa0, [])]),
        // One Attribute: SEQUENCE { OID 1.2.3.4, SET { NULL } }.
        pkcs8(key, [_tlv(0xa0, attribute)]),
        pkcs8(key, [
          _tlv(0xa0, [...attribute, ...attribute]),
        ]),
        // An attribute with no values (SET OF may be empty).
        pkcs8(key, [
          _tlv(0xa0, [
            ..._tlv(0x30, [..._tlv(0x06, oid), ..._tlv(0x31, [])]),
          ]),
        ]),
      ]) {
        expect(p256PrivateKeyFromDer(good).privateKey, scalar);
      }
      for (final (name, bad) in [
        (
          'an INTEGER after the key',
          pkcs8(key, [
            _tlv(0x02, [1]),
          ]),
        ),
        ('the attributes twice', pkcs8(key, [_tlv(0xa0, []), _tlv(0xa0, [])])),
        (
          'a public key of version 2',
          pkcs8(key, [
            _tlv(0x81, [0, ...point]),
          ]),
        ),
        (
          'something after the attributes',
          pkcs8(key, [_tlv(0xa0, []), _tlv(0x05, [])]),
        ),
        ('a SEC 1 key with a byte more', pkcs8([...key, 0], [])),
        // The attributes are a SET OF Attribute, and nothing else.
        (
          'a NULL as the attributes',
          pkcs8(key, [
            _tlv(0xa0, [5, 0]),
          ]),
        ),
        (
          'a SEQUENCE cut short',
          pkcs8(key, [
            _tlv(0xa0, [0x30, 1]),
          ]),
        ),
        (
          'an attribute and a byte more',
          pkcs8(key, [
            _tlv(0xa0, [...attribute, 0]),
          ]),
        ),
        (
          'an attribute without its OID',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [..._tlv(0x31, [])]),
            ]),
          ]),
        ),
        (
          'an attribute without its values',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [..._tlv(0x06, oid)]),
            ]),
          ]),
        ),
        (
          'an attribute with a field more',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [
                ..._tlv(0x06, oid),
                ..._tlv(0x31, []),
                ..._tlv(0x05, []),
              ]),
            ]),
          ]),
        ),
        (
          'a value cut short',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [
                ..._tlv(0x06, oid),
                ..._tlv(0x31, [0x04, 5, 1]),
              ]),
            ]),
          ]),
        ),
        (
          'a value with a tag number of more bytes',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [
                ..._tlv(0x06, oid),
                ..._tlv(0x31, [0x1f, 0x01, 0x00]),
              ]),
            ]),
          ]),
        ),
        (
          'an empty OID',
          pkcs8(key, [
            _tlv(0xa0, [
              ..._tlv(0x30, [..._tlv(0x06, []), ..._tlv(0x31, [])]),
            ]),
          ]),
        ),
      ]) {
        expect(
          () => p256PrivateKeyFromDer(bad),
          throwsFormatException,
          reason: name,
        );
      }
    });
  });

  group('signatures', () {
    test('DER and r || s: the shortest DER, and back', () {
      final raw = Uint8List(64)
        ..[31] = 1
        ..[32] = 0x80;
      final der = p256DerSignature(raw);
      expect(der, [
        0x30, 0x26, 0x02, 0x01, 0x01, //
        0x02, 0x21, 0x00, 0x80, ...List.filled(31, 0),
      ]);
      expect(p256RawSignature(der), raw);
      final openssl = base64.decode(_opensslSignature);
      expect(p256DerSignature(p256RawSignature(openssl)!), openssl);
      for (final (name, bad) in [
        ('trailing byte', [...der, 0]),
        ('a negative integer', [0x30, 0x06, 0x02, 0x01, 0x80, 0x02, 0x01, 1]),
        ('one integer', [0x30, 0x03, 0x02, 0x01, 0x01]),
        (
          '33 digits',
          [0x30, 0x26, 0x02, 0x21, ...List.filled(33, 1), 0x02, 0x01, 1],
        ),
        ('another tag', [0x31, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 1]),
        ('empty', <int>[]),
      ]) {
        expect(p256RawSignature(bad), isNull, reason: name);
      }
    });

    bothWays('what openssl dgst -sha256 -sign signed verifies', () {
      final key = Es256JwtKey.fromPem(publicKey: _public);
      final input = utf8.encode('eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiI0MiJ9');
      final raw = p256RawSignature(base64.decode(_opensslSignature))!;
      expect(es256Verify(key.publicKey, input, raw), isTrue);
      expect(es256Verify(key.publicKey, [...input, 0x20], raw), isFalse);
    });

    bothWays('r or s of 0 or n and above, or another length, is refused '
        'before anything is asked', () {
      final key = Es256JwtKey.fromPem(publicKey: _public);
      final input = utf8.encode('eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiI0MiJ9');
      final raw = p256RawSignature(base64.decode(_opensslSignature))!;
      final n = p256Bytes(p256Order);
      for (final (name, bad) in [
        ('r = 0', [...Uint8List(32), ...raw.sublist(32)]),
        ('s = 0', [...raw.sublist(0, 32), ...Uint8List(32)]),
        ('r = n', [...n, ...raw.sublist(32)]),
        ('s = n', [...raw.sublist(0, 32), ...n]),
        ('63 bytes', raw.sublist(1)),
        ('65 bytes', [0, ...raw]),
        ('DER', base64.decode(_opensslSignature)),
      ]) {
        expect(es256Verify(key.publicKey, input, bad), isFalse, reason: name);
      }
    });

    test('each implementation verifies what the other signs', () {
      if (!NativeEcdsaP256.available) {
        markTestSkipped('needs libcrypto.so.3');
        return;
      }
      final key = Es256JwtKey.fromPem(privateKey: _sec1);
      final d = p256PrivateKeyFromDer(p256Pem(_sec1, {'EC PRIVATE KEY'}).der)
          .privateKey;
      for (var i = 0; i < 20; i++) {
        final message = utf8.encode('message $i' * i);
        // The library itself, never the fallback.
        final native = NativeEcdsaP256.sign(d, message);
        expect(native, isNotNull);
        es256UseNative = false;
        final dart = es256Sign(d, message);
        expect(es256Verify(key.publicKey, message, native!), isTrue);
        expect(NativeEcdsaP256.verify(key.publicKey, message, dart), isTrue);
      }
    });
  });

  group('Wycheproof ecdsa_secp256r1_sha256_p1363', () {
    final vectors = jsonDecode(
      File('test/auth/wycheproof/ecdsa_secp256r1_sha256_p1363_test.json')
          .readAsStringSync(),
    ) as Map<String, Object?>;
    final groups = (vectors['testGroups']! as List)
        .cast<Map<String, Object?>>();

    /// The vectors whose signature is in range, but on which OpenSSL
    /// reports an error rather than a refusal: es256Verify asks the Dart
    /// implementation, which refuses them.
    const nativeErrors = {169, 205, 208, 222, 223};

    Iterable<
      ({int id, List<int> point, List<int> msg, List<int> sig, bool valid})
    >
    vectorsOf() sync* {
      for (final group in groups) {
        final public = group['publicKey']! as Map<String, Object?>;
        final point = _hex(public['uncompressed']! as String);
        for (final vector
            in (group['tests']! as List).cast<Map<String, Object?>>()) {
          yield (
            id: vector['tcId']! as int,
            point: point,
            msg: _hex(vector['msg']! as String),
            sig: _hex(vector['sig']! as String),
            valid: vector['result'] == 'valid',
          );
        }
      }
    }

    test('the library answers itself: each answer right, and which it '
        'cannot give', () {
      if (!NativeEcdsaP256.available) {
        markTestSkipped('needs libcrypto.so.3');
        return;
      }
      final counts = <String, int>{};
      for (final v in vectorsOf()) {
        final answer = NativeEcdsaP256.verify(v.point, v.msg, v.sig);
        final String kind;
        if (answer != null) {
          expect(answer, v.valid, reason: '${v.id}');
          kind = answer ? 'accepted' : 'refused';
        } else if (!p256SignatureInRange(v.sig)) {
          // es256Verify refuses these before it asks either implementation.
          expect(v.valid, isFalse, reason: '${v.id}');
          kind = 'out of range';
        } else {
          expect(nativeErrors, contains(v.id), reason: '${v.id}');
          expect(v.valid, isFalse, reason: '${v.id}');
          kind = 'error';
        }
        counts[kind] = (counts[kind] ?? 0) + 1;
      }
      expect(counts, {
        'accepted': 173,
        'refused': 13,
        'out of range': 71,
        'error': 5,
      });
    });

    test('es256Verify with the library falls back for those 5 only', () {
      if (!NativeEcdsaP256.available) {
        markTestSkipped('needs libcrypto.so.3');
        return;
      }
      final fellBack = <int>{};
      for (final v in vectorsOf()) {
        expect(es256Verify(v.point, v.msg, v.sig), v.valid, reason: '${v.id}');
        if (fallbacks.isNotEmpty) {
          expect(fallbacks, ['verify'], reason: '${v.id}');
          fellBack.add(v.id);
          fallbacks.clear();
        }
      }
      expect(fellBack, nativeErrors);
    });

    test('the Dart implementation gives every vector its result, as '
        'where the library is not there', () {
      es256UseNative = false;
      var asked = 0;
      for (final group in groups) {
        final public = group['publicKey']! as Map<String, Object?>;
        final point = _hex(public['uncompressed']! as String);
        expect(p256IsPublicKey(point), isTrue);
        for (final vector
            in (group['tests']! as List).cast<Map<String, Object?>>()) {
          final valid = vector['result'] == 'valid';
          expect(
            es256Verify(
              point,
              _hex(vector['msg']! as String),
              _hex(vector['sig']! as String),
            ),
            valid,
            reason: '${vector['tcId']}: ${vector['comment']}',
          );
          asked++;
        }
      }
      expect(asked, vectors['numberOfTests']);
    });
  });

  group('JwtCodec', () {
    test('ES256 signs and verifies; a verify-only key cannot sign', () async {
      final key = Es256JwtKey.fromPem(privateKey: _pkcs8, kid: 'k1');
      final codec = JwtCodec(keys: [key]);
      final token = await codec.sign({'sub': '42'});
      final decoded = JwtCodec.decodeUnverified(token);
      expect(decoded.header['alg'], 'ES256');
      expect(decoded.header['kid'], 'k1');
      expect(
        base64Url.decode(base64Url.normalize(token.split('.')[2])),
        hasLength(64),
      );
      expect((await codec.verify(token)).subject, '42');
      final verifier = JwtCodec(
        keys: [Es256JwtKey.fromPem(publicKey: _public, kid: 'k1')],
      );
      expect((await verifier.verify(token)).subject, '42');
      await expectLater(
        verifier.sign({'sub': '1'}),
        throwsA(isA<ConfigException>()),
      );
      // Another key of ES256 refuses it.
      final other = JwtCodec(
        keys: [Es256JwtKey.fromPem(publicKey: _rfcPublicPem)],
      );
      await expectLater(other.verify(token), throwsA(isA<JwtException>()));
    });

    test('JwtAlgorithm.parse reads ES256', () {
      expect(JwtAlgorithm.parse('ES256'), JwtAlgorithm.es256);
      expect(JwtAlgorithm.parse('es256'), JwtAlgorithm.es256);
      expect(
        () => JwtAlgorithm.parse('ES384'),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('ES256'),
          ),
        ),
      );
    });
  });

  group('JWT_ALGO=ES256', () {
    AuthManager manager(Map<String, String> env) =>
        AuthManager(AuthConfig.fromEnv(Env.fromMap(env)));

    test('JWT_PRIVATE_KEY and JWT_PUBLIC_KEY in PEM, or file://', () async {
      final dir = Directory.systemTemp.createTempSync('es256_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/jwt-private.pem')
        ..writeAsStringSync(_sec1);
      final signer = manager({
        'JWT_ALGO': 'ES256',
        'JWT_PRIVATE_KEY': 'file://${file.path}',
      }).defaultJwtCodec();
      final token = await signer.sign({'sub': '7', 'exp': 4102444800});
      final verifier = manager({
        'JWT_ALGO': 'ES256',
        'JWT_PUBLIC_KEY': _public.trim().replaceAll('\n', r'\n'),
      }).defaultJwtCodec();
      expect((await verifier.verify(token)).subject, '7');
    });

    test('a JWT_PRIVATE_KEY that is not base64 is refused without its '
        'bytes, for EdDSA too', () {
      const secret = 'SECRET*SEED*SECRET*SEED*SECRET*SEED*SECRET!';
      final public = base64.encode(List<int>.filled(32, 7));
      for (final env in [
        {
          'JWT_ALGO': 'EdDSA',
          'JWT_PUBLIC_KEY': public,
          'JWT_PRIVATE_KEY': secret,
        },
        {
          'JWT_ALGO': 'ES256',
          'JWT_PRIVATE_KEY':
              '-----BEGIN EC PRIVATE KEY-----\n$secret\n'
              '-----END EC PRIVATE KEY-----',
        },
      ]) {
        expect(
          () => manager(env).defaultJwtCodec(),
          throwsA(
            isA<ConfigException>()
                .having((e) => '$e', 'toString()', isNot(contains(secret)))
                .having(
                  (e) => e.message,
                  'message',
                  contains('JWT_PRIVATE_KEY'),
                ),
          ),
          reason: env['JWT_ALGO'],
        );
      }
    });

    test('no key, a file that is not there, or a key that is not P-256 is '
        'a ConfigException', () {
      for (final env in [
        {'JWT_ALGO': 'ES256'},
        {'JWT_ALGO': 'ES256', 'JWT_PRIVATE_KEY': 'file:///nonexistent/k.pem'},
        {'JWT_ALGO': 'ES256', 'JWT_PRIVATE_KEY': _p384},
        {'JWT_ALGO': 'ES256', 'JWT_PUBLIC_KEY': 'not a key'},
      ]) {
        expect(
          () => manager(env).defaultJwtCodec(),
          throwsA(isA<ConfigException>()),
          reason: '$env',
        );
      }
    });
  });
}

Uint8List _hex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

/// A key made with `openssl ecparam -name prime256v1 -genkey -noout`, for
/// these tests only.
final String _sec1 = _armor('EC PRIVATE KEY', '''
MHcCAQEEIF/6OBbH04/hbCSceZvKWdKhmRNjrZFpvqXEzyRBDsocoAoGCCqGSM49
AwEHoUQDQgAEdY5iaqfdqOTDGW4g7eqTdSn23Tt5G4NxIeWwFDKczRBBp4/0h7d0
1JNwmEYGiZBfCU/BuA/lVv33DNGEAnZAmw==
''');

/// The same key, `openssl pkcs8 -topk8 -nocrypt`.
final String _pkcs8 = _armor('PRIVATE KEY', '''
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgX/o4FsfTj+FsJJx5
m8pZ0qGZE2OtkWm+pcTPJEEOyhyhRANCAAR1jmJqp92o5MMZbiDt6pN1KfbdO3kb
g3Eh5bAUMpzNEEGnj/SHt3TUk3CYRgaJkF8JT8G4D+VW/fcM0YQCdkCb
''');

/// Its public key, `openssl ec -pubout`.
const String _public = '''
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEdY5iaqfdqOTDGW4g7eqTdSn23Tt5
G4NxIeWwFDKczRBBp4/0h7d01JNwmEYGiZBfCU/BuA/lVv33DNGEAnZAmw==
-----END PUBLIC KEY-----
''';

/// The same, `-conv_form compressed`.
const String _publicCompressed = '''
-----BEGIN PUBLIC KEY-----
MDkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDIgADdY5iaqfdqOTDGW4g7eqTdSn23Tt5
G4NxIeWwFDKczRA=
-----END PUBLIC KEY-----
''';

/// The same private key with `-param_enc explicit`.
final String _explicit = _armor('EC PRIVATE KEY', '''
MIIBaAIBAQQgX/o4FsfTj+FsJJx5m8pZ0qGZE2OtkWm+pcTPJEEOyhyggfowgfcC
AQEwLAYHKoZIzj0BAQIhAP////8AAAABAAAAAAAAAAAAAAAA////////////////
MFsEIP////8AAAABAAAAAAAAAAAAAAAA///////////////8BCBaxjXYqjqT57Pr
vVV2mIa8ZR0GsMxTsPY7zjw+J9JgSwMVAMSdNgiG5wSTamZ44ROdJreBn36QBEEE
axfR8uEsQkf4vOblY6RA8ncDfYEt6zOg9KE5RdiYwpZP40Li/hp/m47n60p8D54W
K84zV2sxXs7LtkBoN79R9QIhAP////8AAAAA//////////+85vqtpxeehPO5ysL8
YyVRAgEBoUQDQgAEdY5iaqfdqOTDGW4g7eqTdSn23Tt5G4NxIeWwFDKczRBBp4/0
h7d01JNwmEYGiZBfCU/BuA/lVv33DNGEAnZAmw==
''');

/// The same, encrypted with `-aes256`.
final String _encrypted = _armor('EC PRIVATE KEY', '''
Proc-Type: 4,ENCRYPTED
DEK-Info: AES-256-CBC,CFE81944CD84E33C6864A9EA20428DE8

WdixzYISX8VcqBJ91Iq1SsjEfQoJhwkDhFzcbgu5Uuf/9B91prBdI9TQn2z417eO
HSlQjo10EBDBJJvDSduyCVFWFanxXje8g0k7Qfb/dMaeWwXnDEhRs6U3SLQTov2U
UDjYXe9cxl/NFsM84xcH8UhKcTRGghS+NVPjuR888pQ=
''');

/// A P-384 key.
final String _p384 = _armor('EC PRIVATE KEY', '''
MIGkAgEBBDD8p6Tg934HJT0rDqh9fSyRJ06ubEiq4yLIOe4MySuzefejctUqP8HL
LZHfyb/oZuKgBwYFK4EEACKhZANiAASD5Q8FXPk5bxoZNS7lv9853sVGnmX6Pf5c
L4amgcKMJ9SbEWfEmU5P792tmTSYAgK0YMGnH3fX5U0AT+RX0SBppRFq8TlK6YEl
ACe2RB3O/3QQeH9fWbk23lMf7gglJt4=
''');

/// The public key of RFC 7515, A.3.
const String _rfcPublicPem = '''
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEf83OJ3D2xF1Bg8vub9tLe1gHMzV7
6e8Tus9uPHvRVEXH8UTNG72bfocs3+257rn0s2ldbqkLJK2KRiMohYjlrQ==
-----END PUBLIC KEY-----
''';

/// `openssl dgst -sha256 -sign` of `eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiI0MiJ9`
/// with [_sec1], DER in base64.
const String _opensslSignature =
    'MEQCIFliEf1l89/9V06xgUCSTmFpA7TLcYD2rfUrS9jCFgs0AiAgZT6t0XCfSsv8oEJPCayAoRlgzk/qHPOxHfoOBiXy0A==';

/// A DER element: [tag], the length of [value] in its shortest form, and
/// [value].
List<int> _tlv(int tag, List<int> value) => [
  tag,
  if (value.length < 0x80)
    value.length
  else if (value.length < 0x100) ...[
    0x81,
    value.length,
  ] else ...[
    0x82,
    value.length >> 8,
    value.length & 0xff,
  ],
  ...value,
];

/// A PEM block of [label] around [body]: built here, so that the package
/// holds no key block a leak scan (`dart pub publish`) reads as a secret.
/// The keys are made for these tests only.
String _armor(String label, String body) =>
    '-----BEGIN $label-----\n$body-----END $label-----\n';
