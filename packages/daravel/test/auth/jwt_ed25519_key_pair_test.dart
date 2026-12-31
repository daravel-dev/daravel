import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart' as cg;
import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/ed25519_key_pairs.dart';
import 'package:test/test.dart';

/// The Ed25519 key pair of a signing key is derived from its seed once and
/// used again by the later signatures (#523, step 1). What must not change:
/// the tokens, byte for byte, and who gets which error.
void main() {
  // RFC 8032, section 7.1, test 1 and test 2.
  final seed = _hex(
    '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
  );
  final public = _hex(
    'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
  );
  final seed2 = _hex(
    '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
  );
  final public2 = _hex(
    '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
  );

  // The Dart implementation is what derives and keeps a key pair: these
  // tests are about it. test/auth/native_ed25519_test.dart has libcrypto.
  setUpAll(() => ed25519UseNative = false);

  DateTime clock() => DateTime.utc(2026, 11, 30, 12);

  /// A new key object with lists of its own.
  Ed25519JwtKey keyOf(List<int> seed, List<int> public, {String? kid}) =>
      Ed25519JwtKey(
        publicKey: List<int>.of(public),
        seed: List<int>.of(seed),
        kid: kid,
      );

  JwtCodec codecOf(JwtKey key) => JwtCodec(keys: [key], clock: clock);

  // The four tokens below were produced by the code before this change
  // (origin/main at e810ad72, which derived the pair for every signature),
  // with the seed of RFC 8032 test 1, the clock above and these claims.
  const codecToken =
      'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCIsImtpZCI6ImVkLTEifQ.'
      'eyJpc3MiOiJkYXJhdmVsIiwiYXVkIjoiYXBpIiwiaWF0IjoxNzk2MDQwMDAwLCJzdWIi'
      'OiI0MiIsImV4cCI6MTc5NjA0MDAwMCwicm9sZSI6ImFkbWluIn0.'
      '5O8oS_EtntokIU2NkvztPU0FEvkg8xgkrBGHXzsvob1zs0PeuPctbUSRuHUYb15n-b6s'
      'VXPI6jOcF0v93jV2CQ';
  const plainToken =
      'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCJ9.'
      'eyJpYXQiOjE3OTYwNDAwMDAsInN1YiI6IjQyIn0.'
      'LAyD0-ZWLb9ihrf949EXGJJWBvgAGKr8MRgdi_pVZub_78c4ODWr41j_uHKvMEUQ6WL-'
      'J177QjfxC1iO5UlnAg';
  const guardToken =
      'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCIsImtpZCI6ImVkLTEifQ.'
      'eyJpc3MiOiJkYXJhdmVsIiwiYXVkIjoiYXBpIiwiaWF0IjoxNzk2MDQwMDAwLCJzdWIi'
      'OiI3IiwiZXhwIjoxNzk2MDQwOTAwLCJqdGkiOiJmaXhlZC1qdGkifQ.'
      'ibU2NoRuap9XUSsRGKWYWHG5Ks4tOhEp0sYd2M01IrGVfU1AbgQY6dWRZ2cRCmeygN4u'
      'bhMMl7g6KsJpIcs6CA';
  const tymonToken =
      'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCJ9.'
      'eyJpYXQiOjE3OTYwNDAwMDAsImlzcyI6Imh0dHBzOi8vZXhhbXBsZS50ZXN0Iiwic3Vi'
      'IjoiNyIsImV4cCI6MTc5NjA0MzYwMCwibmJmIjoxNzk2MDQwMDAwLCJqdGkiOiJmaXhl'
      'ZC1qdGkiLCJwcnYiOiIyM2JkNWM4OTQ5ZjYwMGFkYjM5ZTcwMWM0MDA4NzJkYjdhNTk3'
      'NmY3In0.'
      'la2qlfFlB0kF-B1DSJ7Ste8Jsm6aAW6dJ-jx_stofc212-YNiyn6W5rfddvSY0u5yRTf'
      'Q4JWNKMUvUL5ytK_Dg';

  group('the signature bytes', () {
    test('RFC 8032 test 1: the public key, and the signature of the empty '
        'message', () async {
      final pair = await cg.Ed25519().newKeyPairFromSeed(seed);
      expect((await pair.extractPublicKey()).bytes, public);
      const signature =
          'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
          '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b';
      final key = keyOf(seed, public);
      // Twice: the pair derived, then the pair kept.
      expect(await signEd25519(key, key.seed!, const <int>[]), _hex(signature));
      expect(await signEd25519(key, key.seed!, const <int>[]), _hex(signature));
      expect(ed25519DerivationsOf(key), 1);
    });

    test('RFC 8032 test 2: one byte', () async {
      const signature =
          '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
          '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00';
      final key = keyOf(seed2, public2);
      expect(await signEd25519(key, key.seed!, const [0x72]), _hex(signature));
      expect(await signEd25519(key, key.seed!, const [0x72]), _hex(signature));
    });

    test('RFC 8037 appendix A.4: the JWS of the same key', () async {
      const input = 'eyJhbGciOiJFZERTQSJ9.RXhhbXBsZSBvZiBFZDI1NTE5IHNpZ25pbmc';
      const signature =
          'hgyY0il_MGCjP0JzlnLWG1PPOt7-09PGcvMg3AIbQR6dWbhijcNR4ki4iylGjg5BhVsP'
          't9g7sVvpAr_MuM0KAg';
      final key = keyOf(seed, public);
      for (var i = 0; i < 2; i++) {
        final bytes = await signEd25519(key, key.seed!, utf8.encode(input));
        expect(base64Url.encode(bytes).replaceAll('=', ''), signature);
      }
    });

    test('the tokens of the codec are those of the code before', () async {
      final key = keyOf(seed, public, kid: 'ed-1');
      final codec = JwtCodec(
        keys: [key],
        clock: clock,
        issuer: 'daravel',
        audience: 'api',
      );
      final plain = codecOf(keyOf(seed, public));
      // Three times each: the first derives, the others use the pair.
      for (var i = 0; i < 3; i++) {
        expect(
          await codec.sign({'sub': '42', 'exp': 1796040000, 'role': 'admin'}),
          codecToken,
        );
        expect(await plain.sign({'sub': '42'}), plainToken);
      }
      expect(ed25519DerivationsOf(key), 1);
      // And the public key of the vector verifies them.
      final verifier = JwtCodec(
        keys: [Ed25519JwtKey(publicKey: public)],
        clock: clock,
      );
      expect((await verifier.verify(plainToken)).subject, '42');
    });

    test('the tokens a guard issues are those of the code before', () async {
      final key = keyOf(seed, public, kid: 'ed-1');
      final guard = JwtGuard<_User>(
        name: 'jwt',
        provider: _Users(),
        codec: JwtCodec(
          keys: [key],
          clock: clock,
          issuer: 'daravel',
          audience: 'api',
        ),
        ttl: const Duration(minutes: 15),
        clock: clock,
      );
      final tymonKey = keyOf(seed, public);
      final tymon = JwtGuard<_User>(
        name: 'jwt',
        provider: _Users(),
        codec: codecOf(tymonKey),
        subjectClass: r'App\Models\User',
        issuerClaim: 'https://example.test',
        clock: clock,
      );
      const jti = {'jti': 'fixed-jti'};
      for (var i = 0; i < 3; i++) {
        expect(await guard.issue(const _User(7), claims: jti), guardToken);
        expect(await tymon.issue(const _User(7), claims: jti), tymonToken);
      }
      expect(ed25519DerivationsOf(key), 1);
      expect(ed25519DerivationsOf(tymonKey), 1);
    });

    test('random seeds and messages, keys taken in any order: every token '
        'is the one the code before signs', () async {
      final random = Random(523);
      // One kid for all of them: nothing but the key object and its seed
      // may decide which pair signs.
      final keys = [
        for (var i = 0; i < 6; i++)
          Ed25519JwtKey(
            publicKey: public,
            seed: List<int>.generate(32, (_) => random.nextInt(256)),
            kid: 'one',
          ),
      ];
      final codec = JwtCodec(keys: keys, clock: clock);
      final signed = <Ed25519JwtKey>{};
      for (var i = 0; i < 60; i++) {
        final key = keys[random.nextInt(keys.length)];
        signed.add(key);
        final claims = {'sub': '${random.nextInt(1 << 32)}', 'n': i};
        final token = await codec.sign(claims, key: key);
        expect(token, await _tokenBefore(key, claims, clock()), reason: '$i');
      }
      expect(signed, hasLength(keys.length));
      for (final key in keys) {
        expect(ed25519DerivationsOf(key), 1);
      }
    });
  });

  group('one derivation for a key', () {
    test('25 tokens, one derivation; the tokens differ and verify', () async {
      final key = keyOf(seed, public);
      final codec = codecOf(key);
      expect(ed25519DerivationsOf(key), 0);
      final tokens = <String>{};
      for (var i = 0; i < 25; i++) {
        final token = await codec.sign({'sub': '$i'});
        expect((await codec.verify(token)).subject, '$i');
        tokens.add(token);
      }
      expect(tokens, hasLength(25));
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a key in two codecs, and one passed to sign(), is derived '
        'once', () async {
      final key = keyOf(seed, public);
      final first = codecOf(key);
      final second = JwtCodec(keys: [key], clock: clock, issuer: 'other');
      final hmac = JwtCodec(
        keys: [
          HmacJwtKey.fromString('a-very-long-secret-of-at-least-32-bytes!'),
        ],
        clock: clock,
      );
      expect(await first.sign({'sub': '42'}), plainToken);
      await second.sign({'sub': '42'});
      // The key is not in this codec's ring.
      expect(await hmac.sign({'sub': '42'}, key: key), plainToken);
      expect(ed25519DerivationsOf(key), 1);
    });

    test('two keys with the same bytes: each is derived once, and they '
        'sign the same token', () async {
      final first = keyOf(seed, public);
      final second = keyOf(seed, public);
      for (var i = 0; i < 3; i++) {
        expect(await codecOf(first).sign({'sub': '42'}), plainToken);
        expect(await codecOf(second).sign({'sub': '42'}), plainToken);
      }
      expect(ed25519DerivationsOf(first), 1);
      expect(ed25519DerivationsOf(second), 1);
    });

    test('two keys with one kid and different seeds sign differently, each '
        'derived once', () async {
      final first = keyOf(seed, public, kid: 'k');
      final second = keyOf(seed2, public2, kid: 'k');
      final a = <String>{};
      final b = <String>{};
      for (var i = 0; i < 3; i++) {
        a.add(await codecOf(first).sign({'sub': '42'}));
        b.add(await codecOf(second).sign({'sub': '42'}));
      }
      expect(a.single, await _tokenBefore(first, {'sub': '42'}, clock()));
      expect(b.single, await _tokenBefore(second, {'sub': '42'}, clock()));
      expect(a.single, isNot(b.single));
      // Each token verifies with its own public key only.
      expect((await codecOf(first).verify(a.single)).subject, '42');
      expect((await codecOf(second).verify(b.single)).subject, '42');
      expect(
        () => codecOf(first).verify(b.single),
        throwsA(isA<JwtException>()),
      );
      expect(ed25519DerivationsOf(first), 1);
      expect(ed25519DerivationsOf(second), 1);
    });

    test('a const key', () async {
      // Used by this test only: equal const keys are one object.
      const key = Ed25519JwtKey(
        publicKey: <int>[
          0xfc, 0x51, 0xcd, 0x8e, 0x62, 0x18, 0xa1, 0xa3, //
          0x8d, 0xa4, 0x7e, 0xd0, 0x02, 0x30, 0xf0, 0x58,
          0x08, 0x16, 0xed, 0x13, 0xba, 0x33, 0x03, 0xac,
          0x5d, 0xeb, 0x91, 0x15, 0x48, 0x90, 0x80, 0x25,
        ],
        seed: <int>[
          0xc5, 0xaa, 0x8d, 0xf4, 0x3f, 0x9f, 0x83, 0x7b, //
          0xed, 0xb7, 0x44, 0x2f, 0x31, 0xdc, 0xb7, 0xb1,
          0x66, 0xd3, 0x85, 0x35, 0x07, 0x6f, 0x09, 0x4b,
          0x85, 0xce, 0x3a, 0x2e, 0x0b, 0x44, 0x58, 0xf7,
        ],
      );
      final codec = codecOf(key);
      final expected = await _tokenBefore(key, {'sub': '42'}, clock());
      for (var i = 0; i < 3; i++) {
        final token = await codec.sign({'sub': '42'});
        expect(token, expected);
        // RFC 8032 test 3: this public key belongs to this seed.
        expect((await codec.verify(token)).subject, '42');
      }
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a seed with elements outside 0..255 signs as its low bytes, as '
        'before, and is derived once', () async {
      final key = Ed25519JwtKey(
        publicKey: public,
        seed: [
          for (var i = 0; i < 32; i++) i.isEven ? seed[i] + 256 : seed[i] - 256,
        ],
      );
      for (var i = 0; i < 3; i++) {
        // The code before signed this token for this list too.
        expect(await codecOf(key).sign({'sub': '42'}), plainToken);
      }
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a key that only verifies cannot sign, and derives '
        'nothing', () async {
      final key = Ed25519JwtKey(publicKey: public);
      final codec = codecOf(key);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          codec.sign({'sub': '1'}),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              'This Ed25519 key has no private seed and cannot sign.',
            ),
          ),
        );
      }
      expect(ed25519DerivationsOf(key), 0);
      expect((await codec.verify(plainToken)).subject, '42');
    });
  });

  group('a seed changed in place', () {
    test('the next token is signed by the seed the key holds now', () async {
      final seedList = List<int>.of(seed);
      final publicList = List<int>.of(public);
      final key = Ed25519JwtKey(publicKey: publicList, seed: seedList);
      final codec = codecOf(key);
      const claims = {'sub': '42'};
      expect(await codec.sign(claims), plainToken);
      expect(await codec.sign(claims), plainToken);
      expect(ed25519DerivationsOf(key), 1);

      seedList.setAll(0, seed2);
      publicList.setAll(0, public2);
      final second = await codec.sign(claims);
      expect(second, isNot(plainToken));
      expect(
        second,
        await _tokenBefore(keyOf(seed2, public2), claims, clock()),
      );
      expect((await codec.verify(second)).subject, '42');
      expect(await codec.sign(claims), second);
      expect(ed25519DerivationsOf(key), 2);

      // Back again: the pair kept is that of the last seed only.
      seedList.setAll(0, seed);
      expect(await codec.sign(claims), plainToken);
      expect(ed25519DerivationsOf(key), 3);
    });

    test('one bit of any byte', () async {
      final seedList = List<int>.of(seed);
      final key = Ed25519JwtKey(publicKey: public, seed: seedList);
      final codec = codecOf(key);
      const claims = {'sub': '42'};
      var last = await codec.sign(claims);
      expect(last, plainToken);
      for (var at = 0; at < 32; at++) {
        // Every byte in turn, and every bit of a byte: 0, 1, … 7, 0, …
        seedList[at] ^= 1 << (at % 8);
        final changed = await codec.sign(claims);
        expect(changed, isNot(last), reason: 'byte $at');
        expect(
          changed,
          await _tokenBefore(keyOf(seedList, public), claims, clock()),
          reason: 'byte $at',
        );
        expect(await codec.sign(claims), changed, reason: 'byte $at');
        expect(ed25519DerivationsOf(key), at + 2, reason: 'byte $at');
        last = changed;
      }
    });
  });

  group('a seed that is not 32 bytes', () {
    for (final length in [0, 31, 33, 64]) {
      test('$length bytes: the ArgumentError of before, for every call, '
          'and nothing is kept', () async {
        final key = Ed25519JwtKey(
          publicKey: public,
          seed: List<int>.filled(length, 7),
        );
        final codec = codecOf(key);
        final errors = <Object>[];
        for (var i = 0; i < 3; i++) {
          try {
            await codec.sign({'sub': '1'});
            fail('signed with a seed of $length bytes');
          } on ArgumentError catch (error) {
            expect(error.message, 'Seed must have 32 bytes');
            errors.add(error);
          }
        }
        // Each call derived, and failed, for itself: three attempts and
        // three errors, not one error handed out again.
        expect(ed25519DerivationsOf(key), 3);
        expect(identical(errors[0], errors[1]), isFalse);
        expect(identical(errors[1], errors[2]), isFalse);
      });
    }

    test('two callers at once, each in an error zone of its own: both get '
        'the error, none is left uncaught, none waits', () async {
      final key = Ed25519JwtKey(publicKey: public, seed: seed.sublist(0, 31));
      final codec = codecOf(key);
      final uncaught = <Object>[];
      final results = await Future.wait([
        _inOwnZone(() => codec.sign({'sub': '1'}), uncaught),
        _inOwnZone(() => codec.sign({'sub': '2'}), uncaught),
      ]).timeout(const Duration(seconds: 10));
      expect(results, everyElement(isA<ArgumentError>()));
      expect(identical(results[0], results[1]), isFalse);
      expect(uncaught, isEmpty);
      // A third caller, later and in a third zone, is not handed a failure
      // that was kept.
      final later = await _inOwnZone(
        () => codec.sign({'sub': '3'}),
        uncaught,
      ).timeout(const Duration(seconds: 10));
      expect(later, isA<ArgumentError>());
      expect(uncaught, isEmpty);
      expect(ed25519DerivationsOf(key), 3);
    });

    test('a seed repaired after a failure signs, and a seed broken after a '
        'signature fails', () async {
      final seedList = seed.sublist(0, 31);
      final key = Ed25519JwtKey(publicKey: public, seed: seedList);
      final codec = codecOf(key);
      const claims = {'sub': '42'};
      await expectLater(codec.sign(claims), throwsArgumentError);
      await expectLater(codec.sign(claims), throwsArgumentError);
      seedList.add(seed[31]);
      expect(await codec.sign(claims), plainToken);
      expect(await codec.sign(claims), plainToken);
      expect(ed25519DerivationsOf(key), 3);

      // One byte too many: the pair kept for the 32 bytes is not used.
      seedList.add(0);
      await expectLater(codec.sign(claims), throwsArgumentError);
      await expectLater(codec.sign(claims), throwsArgumentError);
      expect(ed25519DerivationsOf(key), 5);
      // And the 32 bytes again: the pair is still theirs.
      seedList.removeLast();
      expect(await codec.sign(claims), plainToken);
      expect(ed25519DerivationsOf(key), 5);
    });
  });

  group('signatures asked for at once', () {
    test('two first signatures of a key: both tokens are right; each '
        'derives for itself, the later ones do not', () async {
      final key = keyOf(seed, public);
      final codec = codecOf(key);
      final tokens = await Future.wait([
        codec.sign({'sub': '42'}),
        codec.sign({'sub': '43'}),
      ]).timeout(const Duration(seconds: 10));
      expect(tokens[0], plainToken);
      expect(tokens[1], await _tokenBefore(key, {'sub': '43'}, clock()));
      // Nothing is shared between two callers, a pending derivation
      // neither: the two that started before a pair existed each derived.
      expect(ed25519DerivationsOf(key), 2);
      expect(await codec.sign({'sub': '42'}), plainToken);
      final more = await Future.wait([
        for (var i = 0; i < 8; i++) codec.sign({'sub': '$i'}),
      ]);
      for (var i = 0; i < 8; i++) {
        expect(more[i], await _tokenBefore(key, {'sub': '$i'}, clock()));
      }
      expect(ed25519DerivationsOf(key), 2);
    });

    test('two first signatures from two error zones: both get their '
        'token', () async {
      final key = keyOf(seed, public);
      final codec = codecOf(key);
      final uncaught = <Object>[];
      final results = await Future.wait([
        _inOwnZone(() => codec.sign({'sub': '42'}), uncaught),
        _inOwnZone(() => codec.sign({'sub': '42'}), uncaught),
      ]).timeout(const Duration(seconds: 10));
      expect(results, [plainToken, plainToken]);
      expect(uncaught, isEmpty);
      final later = await _inOwnZone(
        () => codec.sign({'sub': '42'}),
        uncaught,
      ).timeout(const Duration(seconds: 10));
      expect(later, plainToken);
      expect(ed25519DerivationsOf(key), 2);
    });

    test('a seed changed while a signature is under way: each token is '
        'signed by the seed its call found', () async {
      final seedList = List<int>.of(seed);
      final key = Ed25519JwtKey(publicKey: public, seed: seedList);
      final codec = codecOf(key);
      const claims = {'sub': '42'};
      final first = codec.sign(claims);
      seedList.setAll(0, seed2);
      final second = codec.sign(claims);
      expect(await first, plainToken);
      expect(
        await second,
        await _tokenBefore(keyOf(seed2, public2), claims, clock()),
      );
      // Whichever derivation ended last, the pair kept is used for the
      // seed it came from only.
      expect(
        await codec.sign(claims),
        await _tokenBefore(keyOf(seed2, public2), claims, clock()),
      );
      seedList.setAll(0, seed);
      expect(await codec.sign(claims), plainToken);
    });
  });

  group('under way when the seed changes', () {
    const claims = {'sub': '42'};
    // What a codec without issuer, audience and kid signs for these claims
    // at this clock: the header and the payload of [plainToken]. Signed as
    // it is by signEd25519 too, so one signature per seed is right for
    // both ways of asking.
    final input = utf8.encode(
      plainToken.substring(0, plainToken.lastIndexOf('.')),
    );
    // Both begin in the call itself, before anything is awaited.
    final ways = <String, Future<List<int>> Function(Ed25519JwtKey key)>{
      'signEd25519': (key) => signEd25519(key, key.seed!, input),
      'JwtCodec.sign': (key) => codecOf(key).sign(claims).then(_signatureOf),
    };
    final before = _Before(input);

    /// The signature is the one of the seed its key held at the call.
    Future<void> expectItsSeed(_Asked asked, String reason) async {
      final signature = await asked.signature;
      expect(signature, await before.signature(asked.seed), reason: reason);
      expect(
        await before.verifies(signature, asked.seed),
        isTrue,
        reason: reason,
      );
    }

    test('one signature, none beside it: it is signed by the seed at its '
        'call, and the next one by the seed the key holds then', () async {
      // As tokens first.
      final seedList = List<int>.of(seed);
      final key = Ed25519JwtKey(publicKey: public, seed: seedList);
      final codec = codecOf(key);
      final first = codec.sign(claims);
      seedList.setAll(0, seed2);
      expect(await first, plainToken);
      // Nothing else was asked meanwhile: what the first signature left
      // behind must not sign for the other seed.
      final next = await codec.sign(claims);
      expect(next, await _tokenBefore(keyOf(seed2, public2), claims, clock()));
      expect((await codecOf(keyOf(seed2, public2)).verify(next)).subject, '42');
      expect(await codec.sign(claims), next);
      expect(ed25519DerivationsOf(key), 2);
      seedList.setAll(0, seed);
      expect(await codec.sign(claims), plainToken);

      // And the seed changed at any microtask depth of the signature.
      for (final MapEntry(key: way, value: ask) in ways.entries) {
        for (var depth = 0; depth <= _depths; depth++) {
          final reason = '$way, depth $depth';
          final list = List<int>.of(seed);
          final key = Ed25519JwtKey(publicKey: public, seed: list);
          final first = _Asked(key, ask);
          await _atDepth(depth, () => list.setAll(0, seed2));
          await first.signature;
          final next = _Asked(key, ask);
          await next.signature;
          await expectItsSeed(first, '$reason: first');
          expect(first.seed, seed);
          await expectItsSeed(next, '$reason: next');
          expect(next.seed, seed2);
          await expectItsSeed(_Asked(key, ask), '$reason: again');
          expect(ed25519DerivationsOf(key), 2, reason: reason);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a second signature for another seed, started at any microtask '
        'depth of the first: each is signed by the seed at its own '
        'call', () async {
      for (final MapEntry(key: way, value: ask) in ways.entries) {
        for (var depth = 0; depth <= _depths; depth++) {
          // Two derivations: the first of the key, then one for the seed
          // changed meanwhile.
          var reason = '$way, depth $depth, miss + miss';
          var list = List<int>.of(seed);
          var key = Ed25519JwtKey(publicKey: public, seed: list);
          final first = _Asked(key, ask);
          final second = await _atDepth(depth, () {
            list.setAll(0, seed2);
            return _Asked(key, ask);
          });
          await first.signature;
          await second.signature;
          await expectItsSeed(first, '$reason: first');
          await expectItsSeed(second, '$reason: second');
          expect([first.seed, second.seed], [seed, seed2]);
          await expectItsSeed(_Asked(key, ask), '$reason: after');
          expect(ed25519DerivationsOf(key), 2, reason: reason);

          // A pair is kept for the first seed; a derivation for the other
          // seed is under way when a signature for the first seed, which
          // needs no derivation, is asked for.
          reason = '$way, depth $depth, hit during miss';
          list = List<int>.of(seed);
          key = Ed25519JwtKey(publicKey: public, seed: list);
          await expectItsSeed(_Asked(key, ask), '$reason: kept');
          list.setAll(0, seed2);
          final miss = _Asked(key, ask);
          final hit = await _atDepth(depth, () {
            list.setAll(0, seed);
            return _Asked(key, ask);
          });
          await hit.signature;
          await miss.signature;
          await expectItsSeed(hit, '$reason: hit');
          await expectItsSeed(miss, '$reason: miss');
          expect([miss.seed, hit.seed], [seed2, seed]);
          await expectItsSeed(_Asked(key, ask), '$reason: after');
          expect(ed25519DerivationsOf(key), 3, reason: reason);

          // The other way round: a signature with the kept pair is under
          // way when one for another seed is asked for.
          reason = '$way, depth $depth, miss during hit';
          list = List<int>.of(seed);
          key = Ed25519JwtKey(publicKey: public, seed: list);
          await expectItsSeed(_Asked(key, ask), '$reason: kept');
          final early = _Asked(key, ask);
          final late = await _atDepth(depth, () {
            list.setAll(0, seed2);
            return _Asked(key, ask);
          });
          await early.signature;
          await late.signature;
          await expectItsSeed(early, '$reason: hit');
          await expectItsSeed(late, '$reason: miss');
          expect([early.seed, late.seed], [seed, seed2]);
          await expectItsSeed(_Asked(key, ask), '$reason: after');
          expect(ed25519DerivationsOf(key), 2, reason: reason);
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('an application with JWT_ALGO=EdDSA', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('daravel_ed_'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<Application> boot(List<int> privateKey) async {
      final app = Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
            'JWT_ALGO': 'EdDSA',
            'JWT_PUBLIC_KEY': base64.encode(public),
            'JWT_PRIVATE_KEY': base64.encode(privateKey),
            'JWT_KID': 'ed-1',
          })
          .withLogLevel(LogLevel.critical)
          .withAuth((auth) => auth.jwt<_User>('jwt', _Users()))
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return app;
    }

    // A request of its own: its scope, its error zone.
    Future<T> inRequest<T>(
      Application app,
      Future<T> Function() body, {
      String? bearer,
    }) => app.run(
      () => Container.current.runScoped('request', (scope) {
        scope.put<Request>(
          Request.fake(
            headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
          ),
        );
        return body();
      }),
    );

    test('the configured key is derived once for the tokens of every '
        'request', () async {
      final app = await boot(seed);
      final keys = await app.run(() async => Auth.jwtGuard('jwt').codec.keys);
      final key = keys.single;
      expect(key, isA<Ed25519JwtKey>());
      expect(ed25519DerivationsOf(key), 0);

      final tokens = <String>[];
      for (var i = 1; i <= 5; i++) {
        tokens.add(await inRequest(app, () => Auth.issueJwt(_User(i))));
      }
      tokens.addAll(
        await Future.wait([
          for (var i = 6; i <= 8; i++)
            inRequest(app, () => Auth.jwtGuard('jwt').issue(_User(i))),
        ]),
      );
      expect(ed25519DerivationsOf(key), 1);
      for (var i = 1; i <= 8; i++) {
        final token = tokens[i - 1];
        expect(JwtCodec.decodeUnverified(token).header, {
          'alg': 'EdDSA',
          'typ': 'JWT',
          'kid': 'ed-1',
        });
        final user = await inRequest(
          app,
          () => Auth.guard('jwt').user(),
          bearer: token,
        );
        expect(user?.authIdentifier, i);
      }
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a missing and a broken key say how a pair is made', () async {
      final made = await Ed25519JwtKey.generate();
      final (key, seed) = (
        base64.encode(made.publicKey),
        base64.encode(made.seed!),
      );
      Future<String> issue(Map<String, String> keys) async {
        final auth = AuthManager(
          AuthConfig.fromEnv(Env.fromMap({'JWT_ALGO': 'EdDSA', ...keys})),
        );
        return auth.defaultJwtCodec().sign({'sub': '7'});
      }

      for (final keys in [
        <String, String>{},
        {'JWT_PUBLIC_KEY': '*'},
        {'JWT_PUBLIC_KEY': key, 'JWT_PRIVATE_KEY': '*'},
      ]) {
        await expectLater(
          issue(keys),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('`Ed25519JwtKey.generate()`'),
                isNot(contains('dartisan')), // It has no such command.
              ),
            ),
          ),
          reason: '$keys',
        );
      }
      expect(
        await issue({'JWT_PUBLIC_KEY': key, 'JWT_PRIVATE_KEY': seed}),
        isNotEmpty,
      );
    });

    test('a JWT_PRIVATE_KEY of another pair than JWT_PUBLIC_KEY issues no '
        'token', () async {
      final app = await boot(seed2);
      for (var i = 0; i < 2; i++) {
        await expectLater(
          inRequest(app, () => Auth.issueJwt(const _User(7))),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('JWT_PUBLIC_KEY'),
                contains('JWT_PRIVATE_KEY'),
                contains('`Ed25519JwtKey.generate()`'),
                isNot(contains('dartisan')),
              ),
            ),
          ),
        );
      }
    });

    test('a JWT_PRIVATE_KEY that is not 32 bytes: every request that '
        'issues a token gets the error, two at once too', () async {
      final app = await boot(seed.sublist(0, 31));
      final keys = await app.run(() async => Auth.jwtGuard('jwt').codec.keys);
      Future<Object> issue(int id) => inRequest<Object>(app, () async {
        try {
          return await Auth.issueJwt(_User(id));
        } on ArgumentError catch (error) {
          return error;
        }
      });
      final results = await Future.wait([issue(1), issue(2)])
          .timeout(const Duration(seconds: 10));
      expect(results, everyElement(isA<ArgumentError>()));
      expect(identical(results[0], results[1]), isFalse);
      expect(
        await issue(3).timeout(const Duration(seconds: 10)),
        isA<ArgumentError>(),
      );
      expect(ed25519DerivationsOf(keys.single), 3);
    });
  });
}

/// How deep into a signature the tests above go, in microtask turns: well
/// past its end (a signature with its derivation takes about six).
const int _depths = 40;

/// Runs [body] after [depth] microtask turns; at once for 0.
Future<T> _atDepth<T>(int depth, T Function() body) {
  final done = Completer<T>();
  void step(int left) {
    if (left == 0) {
      done.complete(body());
    } else {
      scheduleMicrotask(() => step(left - 1));
    }
  }

  step(depth);
  return done.future;
}

/// A signature asked for, and a copy of the seed its key held at the call.
final class _Asked {
  _Asked(Ed25519JwtKey key, Future<List<int>> Function(Ed25519JwtKey key) ask)
    : seed = List<int>.of(key.seed!),
      signature = ask(key);

  /// Taken before the signature is asked for.
  final List<int> seed;

  final Future<List<int>> signature;
}

/// The code before, written out, for one message: the pair derived from
/// the seed for one signature, with `package:cryptography` directly. A
/// signature and a verification are pure, so each distinct question is
/// computed once.
final class _Before {
  _Before(this.message);

  final List<int> message;
  final Map<String, List<int>> _publicKeys = {};
  final Map<String, List<int>> _signatures = {};
  final Map<String, bool> _verified = {};

  /// What signing [message] with [seed] gave.
  Future<List<int>> signature(List<int> seed) async {
    final known = _signatures[seed.join(',')];
    if (known != null) {
      return known;
    }
    final pair = await cg.Ed25519().newKeyPairFromSeed(seed);
    final signature = await cg.Ed25519().sign(message, keyPair: pair);
    _publicKeys[seed.join(',')] = (await pair.extractPublicKey()).bytes;
    return _signatures[seed.join(',')] = signature.bytes;
  }

  /// Whether the public key of [seed] verifies [signature].
  Future<bool> verifies(List<int> signature, List<int> seed) async {
    final question = '${signature.join(',')}/${seed.join(',')}';
    final known = _verified[question];
    if (known != null) {
      return known;
    }
    await this.signature(seed);
    return _verified[question] = await cg.Ed25519().verify(
      message,
      signature: cg.Signature(
        signature,
        publicKey: cg.SimplePublicKey(
          _publicKeys[seed.join(',')]!,
          type: cg.KeyPairType.ed25519,
        ),
      ),
    );
  }
}

/// The signature bytes of [token].
List<int> _signatureOf(String token) {
  final segment = token.substring(token.lastIndexOf('.') + 1);
  return base64Url.decode(segment.padRight((segment.length + 3) ~/ 4 * 4, '='));
}

List<int> _hex(String text) => [
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
];

String _segment(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// The token `JwtCodec.sign` gave for [claims] with [key] before the pair
/// was kept: the key pair derived from the seed for this one signature,
/// with `package:cryptography` directly. Only for a codec without issuer
/// and audience.
Future<String> _tokenBefore(
  Ed25519JwtKey key,
  Map<String, Object?> claims,
  DateTime now,
) async {
  final header = {
    'alg': 'EdDSA',
    'typ': 'JWT',
    if (key.kid != null) 'kid': key.kid,
  };
  final payload = {'iat': now.millisecondsSinceEpoch ~/ 1000, ...claims};
  final input =
      '${_segment(utf8.encode(jsonEncode(header)))}.'
      '${_segment(utf8.encode(jsonEncode(payload)))}';
  final pair = await cg.Ed25519().newKeyPairFromSeed(key.seed!);
  final signature = await cg.Ed25519().sign(utf8.encode(input), keyPair: pair);
  return '$input.${_segment(signature.bytes)}';
}

/// Runs [body] in an error zone of its own, as a request does, and gives
/// what it returned or the error it caught there. An error that reached
/// the zone instead of the caller is added to [uncaught].
Future<Object?> _inOwnZone(
  Future<Object?> Function() body,
  List<Object> uncaught,
) {
  final done = Completer<Object?>();
  runZonedGuarded(() async {
    try {
      done.complete(await body());
    } on Object catch (error) {
      done.complete(error);
    }
  }, (error, _) => uncaught.add(error));
  return done.future;
}

final class _User implements Authenticatable {
  const _User(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _Users implements UserProvider<_User> {
  @override
  Future<_User?> retrieveById(Object id) async => _User(id);

  @override
  Future<_User?> retrieveByCredentials(
    Map<String, Object?> credentials,
  ) async => null;

  @override
  Future<bool> validateCredentials(
    _User user,
    Map<String, Object?> credentials,
  ) async => false;

  @override
  Future<_User?> retrieveByToken(Object id, String token) async => null;

  @override
  Future<void> updateRememberToken(_User user, String token) async {}

  @override
  Future<void> rehashPasswordIfRequired(
    _User user,
    Map<String, Object?> credentials, {
    bool force = false,
  }) async {}

  @override
  String get morphClass => 'users';
}
