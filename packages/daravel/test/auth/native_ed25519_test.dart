import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart' as cg;
import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/ed25519_key_pairs.dart';
import 'package:daravel/src/auth/native_ed25519.dart';
import 'package:test/test.dart';

/// Ed25519 through the system's `libcrypto` (#523, step 2). What must not
/// change: the signatures, byte for byte, and, for everything asked here,
/// what verifies. The Dart implementation (`package:cryptography`) is the
/// reference throughout.
void main() {
  // RFC 8032, section 7.1, test 1 (the empty message) and test 2 (0x72).
  final seed1 = _hex(
    '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
  );
  final public1 = _hex(
    'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
  );
  final signature1 = _hex(
    'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
    '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
  );
  final seed2 = _hex(
    '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
  );
  final public2 = _hex(
    '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
  );
  final signature2 = _hex(
    '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
    '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
  );

  final unavailable = NativeEd25519.available
      ? null
      : 'libcrypto.so.3 is not available here';

  setUp(() => ed25519UseNative = true);
  tearDown(() => ed25519UseNative = true);

  group('where the library is used', () {
    test('Linux only, and not with DARAVEL_NATIVE_CRYPT=false', () {
      expect(NativeEd25519.wanted(linux: true, environment: const {}), isTrue);
      expect(
        NativeEd25519.wanted(linux: false, environment: const {}),
        isFalse,
      );
      expect(
        NativeEd25519.wanted(
          linux: true,
          environment: const {'DARAVEL_NATIVE_CRYPT': 'false'},
        ),
        isFalse,
      );
      expect(
        NativeEd25519.wanted(
          linux: true,
          environment: const {'DARAVEL_NATIVE_CRYPT': 'true'},
        ),
        isTrue,
      );
    });

    test('on Linux in CI the library is there, so the tests below ran', () {
      final ci =
          Platform.environment['CI'] == 'true' &&
          NativeEd25519.wanted(
            linux: Platform.isLinux,
            environment: Platform.environment,
          );
      if (ci) {
        expect(NativeEd25519.available, isTrue);
      }
    });

    test('what EVP_DigestVerify answered: only 1 is a signature that is '
        'right, and only 0 one that is not', () {
      expect(NativeEd25519.verdictOf(1), isTrue);
      expect(NativeEd25519.verdictOf(0), isFalse);
      for (final other in [-1, -2, 2, 255, -(1 << 31), 0x7fffffff]) {
        expect(NativeEd25519.verdictOf(other), isNull, reason: '$other');
      }
    });

    test('a library that is not there is not used', () {
      expect(NativeEd25519.usable('libdaravel-not-there.so.0'), isFalse);
    });

    test(
      'a library without the functions, or with wrong answers, is not used',
      () {
        // The C library opens, and has none of the functions.
        expect(() => DynamicLibrary.open('libc.so.6'), returnsNormally);
        expect(NativeEd25519.usable('libc.so.6'), isFalse);
        expect(NativeEd25519.usable('libcrypto.so.3'), isTrue);
        expect(
          NativeEd25519.usable(
            'libcrypto.so.3',
            knownAnswers: ({
              required sign,
              required verify,
              required publicKeyOf,
            }) => false,
          ),
          isFalse,
        );
        expect(
          NativeEd25519.usable(
            'libcrypto.so.3',
            knownAnswers: ({
              required sign,
              required verify,
              required publicKeyOf,
            }) => throw StateError('no answer'),
          ),
          isFalse,
        );
      },
      skip: NativeEd25519.available ? false : 'needs libcrypto.so.3 on Linux',
    );

    test('without the library every call answers null', () {
      if (NativeEd25519.available) {
        return;
      }
      expect(NativeEd25519.sign(seed1, const <int>[]), isNull);
      expect(NativeEd25519.signingKey(seed1), isNull);
      expect(NativeEd25519.publicKeyOf(seed1), isNull);
      expect(NativeEd25519.verify(public1, const <int>[], signature1), isNull);
    });
  });

  group('the known answers asked when the library is loaded', () {
    // An implementation that knows the two RFC 8032 vectors and nothing
    // else: right wherever the known answers ask.
    bool same(List<int> a, List<int> b) => _hexOf(a) == _hexOf(b);
    Uint8List? sign(List<int> seed, List<int> message) {
      if (same(seed, seed1) && message.isEmpty) {
        return Uint8List.fromList(signature1);
      }
      if (same(seed, seed2) && same(message, const [0x72])) {
        return Uint8List.fromList(signature2);
      }
      return Uint8List(64);
    }

    bool? verify(List<int> publicKey, List<int> message, List<int> signature) =>
        (same(publicKey, public1) &&
            message.isEmpty &&
            same(signature, signature1)) ||
        (same(publicKey, public2) &&
            same(message, const [0x72]) &&
            same(signature, signature2));

    Uint8List? publicKeyOf(List<int> seed) => same(seed, seed1)
        ? Uint8List.fromList(public1)
        : same(seed, seed2)
        ? Uint8List.fromList(public2)
        : Uint8List(32);

    test('an implementation that answers them right passes', () {
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: verify,
          publicKeyOf: publicKeyOf,
        ),
        isTrue,
      );
    });

    test('the library passes them', () {
      expect(
        ed25519KnownAnswers(
          sign: NativeEd25519.sign,
          verify: NativeEd25519.verify,
          publicKeyOf: NativeEd25519.publicKeyOf,
        ),
        isTrue,
      );
    }, skip: unavailable);

    test('one that calls every signature valid fails', () {
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (_, _, _) => true,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
    });

    test('one that calls every signature invalid fails', () {
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (_, _, _) => false,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
    });

    test('one that accepts a signature for another message, or another '
        'key, fails', () {
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (publicKey, message, signature) =>
              (same(publicKey, public1) && same(signature, signature1)) ||
              (same(publicKey, public2) && same(signature, signature2)),
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
        reason: 'the message is not read',
      );
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (publicKey, message, signature) =>
              (message.isEmpty && same(signature, signature1)) ||
              (same(message, const [0x72]) && same(signature, signature2)),
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
        reason: 'the key is not read',
      );
    });

    test('one that does not read the whole signature fails', () {
      bool tail(List<int> a, List<int> b) => same(a.sublist(1), b.sublist(1));
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (publicKey, message, signature) =>
              (same(publicKey, public1) &&
                  message.isEmpty &&
                  tail(signature, signature1)) ||
              (same(publicKey, public2) &&
                  same(message, const [0x72]) &&
                  tail(signature, signature2)),
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
    });

    test('one that is right for one of the two vectors only fails', () {
      bool first(List<int> key, List<int> message, List<int> signature) =>
          same(key, public1) && message.isEmpty && same(signature, signature1);
      bool second(List<int> key, List<int> message, List<int> signature) =>
          same(key, public2) &&
          same(message, const [0x72]) &&
          same(signature, signature2);
      final faulty = <String, (Ed25519Sign, Ed25519Verify, Ed25519PublicKeyOf)>{
        'the first signature for every seed': (
          (_, _) => Uint8List.fromList(signature1),
          verify,
          publicKeyOf,
        ),
        'the second signature for every seed': (
          (_, _) => Uint8List.fromList(signature2),
          verify,
          publicKeyOf,
        ),
        'verifies the first vector only': (sign, first, publicKeyOf),
        'verifies the second vector only': (sign, second, publicKeyOf),
        'the first public key for every seed': (
          sign,
          verify,
          (_) => Uint8List.fromList(public1),
        ),
        'the second public key for every seed': (
          sign,
          verify,
          (_) => Uint8List.fromList(public2),
        ),
      };
      for (final MapEntry(key: what, value: (s, v, p)) in faulty.entries) {
        expect(
          ed25519KnownAnswers(sign: s, verify: v, publicKeyOf: p),
          isFalse,
          reason: what,
        );
      }
    });

    test('one that signs wrong, or derives another public key, fails', () {
      expect(
        ed25519KnownAnswers(
          sign: (_, _) => Uint8List(64),
          verify: verify,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: verify,
          publicKeyOf: (_) => Uint8List(32),
        ),
        isFalse,
      );
    });

    test('one that cannot answer, or throws, fails', () {
      expect(
        ed25519KnownAnswers(
          sign: (_, _) => null,
          verify: verify,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (_, _, _) => null,
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: verify,
          publicKeyOf: (_) => null,
        ),
        isFalse,
      );
      expect(
        ed25519KnownAnswers(
          sign: sign,
          verify: (_, _, _) => throw StateError('no'),
          publicKeyOf: publicKeyOf,
        ),
        isFalse,
      );
    });
  });

  group('the library signs as the Dart implementation does', () {
    test('RFC 8032 tests 1 and 2: public key and signature', () {
      expect(NativeEd25519.publicKeyOf(seed1), public1);
      expect(NativeEd25519.sign(seed1, const <int>[]), signature1);
      expect(NativeEd25519.publicKeyOf(seed2), public2);
      expect(NativeEd25519.sign(seed2, const [0x72]), signature2);
    }, skip: unavailable);

    test('200 random seeds and messages of 0 to 2,000 bytes', () async {
      final random = Random(523);
      for (var i = 0; i < 200; i++) {
        final seed = _bytes(random, 32);
        final message = _bytes(random, i == 0 ? 0 : random.nextInt(2001));
        final pair = await cg.Ed25519().newKeyPairFromSeed(seed);
        expect(
          NativeEd25519.publicKeyOf(seed),
          (await pair.extractPublicKey()).bytes,
          reason: 'seed $i',
        );
        expect(
          NativeEd25519.sign(seed, message),
          (await cg.Ed25519().sign(message, keyPair: pair)).bytes,
          reason: 'seed $i',
        );
      }
    }, skip: unavailable);

    test('a seed that is not 32 bytes, or a message with an element '
        'outside 0..255, is not signed', () {
      expect(NativeEd25519.sign(seed1.sublist(1), const <int>[]), isNull);
      expect(NativeEd25519.sign([...seed1, 0], const <int>[]), isNull);
      expect(NativeEd25519.sign(seed1, const [256]), isNull);
      expect(NativeEd25519.sign(seed1, const [-1]), isNull);
      expect(NativeEd25519.publicKeyOf(seed1.sublist(1)), isNull);
    }, skip: unavailable);
  });

  group('signEd25519', () {
    Ed25519JwtKey keyOf(List<int> seed, List<int> public) => Ed25519JwtKey(
      publicKey: List<int>.of(public),
      seed: List<int>.of(seed),
    );

    test('signs with the library: the bytes of RFC 8032, and no key pair '
        'derived in Dart', () async {
      final key = keyOf(seed1, public1);
      expect(await signEd25519(key, key.seed!, const <int>[]), signature1);
      expect(await signEd25519(key, key.seed!, const <int>[]), signature1);
      expect(ed25519DerivationsOf(key), 0);
    }, skip: unavailable);

    test('with the library turned off, the Dart implementation signs the '
        'same bytes', () async {
      ed25519UseNative = false;
      final key = keyOf(seed1, public1);
      expect(await signEd25519(key, key.seed!, const <int>[]), signature1);
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a seed with elements outside 0..255 signs as its low bytes, as '
        'before', () async {
      final key = keyOf([for (final byte in seed2) byte + 512], public2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
    });

    test('a seed that is not 32 bytes fails as before', () async {
      final key = keyOf(seed1.sublist(1), public1);
      await expectLater(
        signEd25519(key, key.seed!, const <int>[]),
        throwsArgumentError,
      );
    });

    test('the seed list of the caller is left as it was', () async {
      final seed = Uint8List.fromList(seed1);
      await signEd25519(Object(), seed, const <int>[]);
      expect(seed, seed1);
    });

    test('a message the library will not take is left to the Dart '
        'implementation', () async {
      // An element outside 0..255: the library does not sign it.
      const message = [256, 1];
      if (NativeEd25519.available) {
        expect(NativeEd25519.sign(seed1, message), isNull);
      }
      ed25519UseNative = false;
      final reference = await signEd25519(Object(), seed1, message);
      expect(reference, hasLength(64));
      ed25519UseNative = true;
      final key = Object();
      expect(await signEd25519(key, seed1, message), reference);
      // The Dart implementation signed: the key pair was derived.
      expect(ed25519DerivationsOf(key), 1);
    });

    test('a seed changed in place signs as the seed it holds now', () async {
      final key = keyOf(seed1, public1);
      expect(await signEd25519(key, key.seed!, const <int>[]), signature1);
      key.seed!.setAll(0, seed2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
    });
  });

  group('verifyEd25519, in all that is asked here, answers as the Dart '
      'implementation does', () {
    Future<bool> dart(List<int> publicKey, List<int> message, List<int> sig) =>
        cg.Ed25519().verify(
          message,
          signature: cg.Signature(
            sig,
            publicKey: cg.SimplePublicKey(
              publicKey,
              type: cg.KeyPairType.ed25519,
            ),
          ),
        );

    /// What [verifyEd25519] answers, what the Dart implementation answers,
    /// and what the library answers when it is asked ([native] null: it is
    /// not there, or the key is left to Dart).
    Future<void> same(
      List<int> publicKey,
      List<int> message,
      List<int> signature, {
      bool? expected,
      required String reason,
    }) async {
      final reference = await dart(publicKey, message, signature);
      if (expected != null) {
        expect(reference, expected, reason: 'Dart: $reason');
      }
      expect(
        await verifyEd25519(publicKey, message, signature),
        reference,
        reason: reason,
      );
      if (NativeEd25519.available && !ed25519KeyIsDegenerate(publicKey)) {
        expect(
          NativeEd25519.verify(publicKey, message, signature),
          reference,
          reason: 'the library: $reason',
        );
      }
    }

    test('RFC 8032 tests 1 and 2', () async {
      await same(
        public1,
        const <int>[],
        signature1,
        expected: true,
        reason: '1',
      );
      await same(
        public2,
        const [0x72],
        signature2,
        expected: true,
        reason: '2',
      );
      await same(
        public1,
        const [0x72],
        signature1,
        expected: false,
        reason: 'm',
      );
      await same(
        public2,
        const <int>[],
        signature1,
        expected: false,
        reason: 'k',
      );
    });

    test('1,500 signatures: untouched, or one bit of the signature, the '
        'key or the message changed', () async {
      final random = Random(524);
      var valid = 0;
      for (var i = 0; i < 1500; i++) {
        final seed = _bytes(random, 32);
        final message = _bytes(random, 1 + random.nextInt(120));
        final pair = await cg.Ed25519().newKeyPairFromSeed(seed);
        final publicKey = (await pair.extractPublicKey()).bytes.toList();
        final signature = (await cg.Ed25519().sign(
          message,
          keyPair: pair,
        )).bytes.toList();
        switch (i % 4) {
          case 0:
            signature[random.nextInt(64)] ^= 1 << random.nextInt(8);
          case 1:
            publicKey[random.nextInt(32)] ^= 1 << random.nextInt(8);
          case 2:
            message[random.nextInt(message.length)] ^= 1 << random.nextInt(8);
        }
        final reference = await dart(publicKey, message, signature);
        if (reference) {
          valid++;
        }
        await same(publicKey, message, signature, reason: 'case $i');
      }
      // The untouched quarter, and no more than a stray few beside it.
      expect(valid, inInclusiveRange(375, 380));
      // Every one of them is signed and checked by the Dart implementation,
      // more than once: seconds, and on a slow machine many.
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('S + L, the same scalar written again: refused', () async {
      final signature = [
        ...signature2.sublist(0, 32),
        ..._le(_int(signature2.sublist(32)) + _order, 32),
      ];
      await same(
        public2,
        const [0x72],
        signature,
        expected: false,
        reason: 'S+L',
      );
    });

    test(
      'a signature whose R has a small-order point added: refused',
      () async {
        final signer = _Signer(seed1);
        expect(signer.public, public1);
        expect(signer.sign(const <int>[], _identity), signature1);
        final message = utf8.encode('a message');
        for (final point in _smallOrderPoints()) {
          if (point == _identity) {
            continue;
          }
          await same(
            public1,
            message,
            signer.sign(message, point),
            expected: false,
            reason: 'R + ${_hexOf(_encode(point))}',
          );
        }
      },
    );

    test('an R of small order, or not canonical, under an honest key, with '
        'the S that key gives it (S = k * a): answered alike', () async {
      final signer = _Signer(seed1);
      final message = utf8.encode('a message');
      var accepted = 0;
      for (final r in _degenerateKeys()) {
        final signature = signer.signWithR(message, r);
        final reference = await dart(public1, message, signature);
        if (reference) {
          accepted++;
        }
        printOnFailure('R ${_hexOf(r)}: Dart $reference');
        await same(public1, message, signature, reason: 'R ${_hexOf(r)}');
      }
      // R = the identity as RFC 8032 writes it (r = 0) is a signature.
      expect(accepted, greaterThan(0));
    });

    test('a public key with a small-order point added: its own signatures '
        'are refused, and the library is asked', () async {
      final signer = _Signer(seed1);
      final message = utf8.encode('a message');
      final signature = signer.sign(message, _identity);
      for (final point in _smallOrderPoints()) {
        if (point == _identity) {
          continue;
        }
        final mixed = _encode(_add(_decode(public1)!, point));
        expect(ed25519KeyIsDegenerate(mixed), isFalse);
        await same(mixed, message, signature, expected: false, reason: 'A+T');
      }
    });

    test('a public key of small order, or not canonical: every pair of '
        'such a key and such an R, with S = 0, is answered by the Dart '
        'implementation', () async {
      final keys = _degenerateKeys();
      var accepted = 0;
      for (final publicKey in keys) {
        for (final r in keys) {
          for (var i = 0; i < 4; i++) {
            final signature = [...r, ...List<int>.filled(32, 0)];
            final reference = await dart(publicKey, [i], signature);
            if (reference) {
              accepted++;
            }
            expect(
              await verifyEd25519(publicKey, [i], signature),
              reference,
              reason: 'A ${_hexOf(publicKey)} R ${_hexOf(r)} message $i',
            );
          }
        }
      }
      // Some are accepted: the answers are what they were before, which
      // is what is asserted. Such a key must never be configured.
      expect(accepted, greaterThan(0));
    });

    test('a key that is not 32 bytes fails as before; a signature that is '
        'not 64 bytes gets no answer from the library', () async {
      await expectLater(
        verifyEd25519(public1.sublist(1), const <int>[], signature1),
        throwsArgumentError,
      );
      await expectLater(
        verifyEd25519([...public1, 0], const <int>[], signature1),
        throwsArgumentError,
      );
      expect(
        NativeEd25519.verify(public1.sublist(1), const <int>[], signature1),
        isNull,
      );
      expect(
        NativeEd25519.verify(public1, const <int>[], signature1.sublist(1)),
        isNull,
      );
      expect(NativeEd25519.verify(public1, const [256], signature1), isNull);
    });

    test('where the library has no answer, the Dart implementation gives '
        'it, a yes as well as a no', () async {
      // An element outside 0..255: the library does not answer. The Dart
      // implementation reads the low eight bits of each element.
      const right = [0x72 + 256];
      const wrong = [256];
      if (NativeEd25519.available) {
        expect(NativeEd25519.verify(public2, right, signature2), isNull);
        expect(NativeEd25519.verify(public1, wrong, signature1), isNull);
      }
      expect(await dart(public2, right, signature2), isTrue);
      expect(await dart(public1, wrong, signature1), isFalse);
      expect(await verifyEd25519(public2, right, signature2), isTrue);
      expect(await verifyEd25519(public1, wrong, signature1), isFalse);
    });

    test('with the library turned off the answers are the same', () async {
      ed25519UseNative = false;
      expect(await verifyEd25519(public1, const <int>[], signature1), isTrue);
      expect(await verifyEd25519(public1, const [1], signature1), isFalse);
    });
  });

  group('Project Wycheproof, ed25519_test.json', () {
    final vectors = jsonDecode(
      File('test/auth/wycheproof/ed25519_test.json').readAsStringSync(),
    ) as Map<String, Object?>;

    test('its 210 signatures: the 198 of 64 bytes are answered as the '
        'vectors say, and alike by both implementations where both are '
        'asked; the 12 others are asked of neither', () async {
      var asked = 0;
      var askedOfLibrary = 0;
      final tally = <String, int>{};
      for (final group in vectors['testGroups']! as List<Object?>) {
        group as Map<String, Object?>;
        final publicKey = _hex(
          (group['publicKey']! as Map<String, Object?>)['pk']! as String,
        );
        for (final vector in group['tests']! as List<Object?>) {
          vector as Map<String, Object?>;
          final id = 'tcId ${vector['tcId']} (${vector['comment']})';
          final message = _hex(vector['msg']! as String);
          final signature = _hex(vector['sig']! as String);
          final result = vector['result']! as String;
          if (signature.length != 64) {
            // JwtCodec refuses these by their length, before any
            // implementation is asked; the library is not asked either.
            expect(result, 'invalid', reason: id);
            expect(
              NativeEd25519.verify(publicKey, message, signature),
              isNull,
              reason: id,
            );
            tally['not 64 bytes'] = (tally['not 64 bytes'] ?? 0) + 1;
            continue;
          }
          asked++;
          final reference = await cg.Ed25519().verify(
            message,
            signature: cg.Signature(
              signature,
              publicKey: cg.SimplePublicKey(
                publicKey,
                type: cg.KeyPairType.ed25519,
              ),
            ),
          );
          tally['$result: $reference'] =
              (tally['$result: $reference'] ?? 0) + 1;
          expect(
            await verifyEd25519(publicKey, message, signature),
            reference,
            reason: id,
          );
          if (NativeEd25519.available && !ed25519KeyIsDegenerate(publicKey)) {
            askedOfLibrary++;
            expect(
              NativeEd25519.verify(publicKey, message, signature),
              reference,
              reason: 'the library: $id',
            );
          }
        }
      }
      printOnFailure('$tally');
      expect(vectors['numberOfTests'], 210);
      expect(asked, 198);
      expect(tally, _wycheproofTally);
      if (NativeEd25519.available) {
        expect(askedOfLibrary, _wycheproofAskedOfLibrary);
      }
    });
  });

  group('which public keys are left to the Dart implementation', () {
    test('the eight points of small order, in every encoding', () {
      final points = _smallOrderPoints();
      expect(points.map((p) => _hexOf(_encode(p))).toSet(), hasLength(8));
      for (final point in points) {
        // Small order: eight times the point is the identity.
        var multiple = _identity;
        for (var i = 0; i < 8; i++) {
          multiple = _add(multiple, point);
        }
        expect(multiple, _identity);
        final encoded = _encode(point);
        expect(
          ed25519KeyIsDegenerate(encoded),
          isTrue,
          reason: _hexOf(encoded),
        );
        // The same y with the other sign bit: for x = 0 that is not a
        // canonical encoding, and elsewhere it is the negated point.
        final flipped = [...encoded]..[31] ^= 0x80;
        expect(
          ed25519KeyIsDegenerate(flipped),
          isTrue,
          reason: _hexOf(flipped),
        );
      }
    });

    test('every y of p and above, the encodings that are not canonical', () {
      for (var extra = 0; extra < 19; extra++) {
        final y = _le(_p + BigInt.from(extra), 32);
        expect(y[31] & 0x80, 0);
        expect(ed25519KeyIsDegenerate(y), isTrue, reason: 'p + $extra');
        expect(
          ed25519KeyIsDegenerate([...y]..[31] |= 0x80),
          isTrue,
          reason: 'p + $extra with the sign bit',
        );
      }
    });

    test('keys of other lengths, or with an element outside 0..255', () {
      expect(ed25519KeyIsDegenerate(public1.sublist(1)), isTrue);
      expect(ed25519KeyIsDegenerate([...public1, 0]), isTrue);
      expect(ed25519KeyIsDegenerate([...public1]..[5] = 256), isTrue);
      expect(ed25519KeyIsDegenerate([...public1]..[5] = -1), isTrue);
    });

    test('500 public keys of random seeds are not among them, nor is the '
        'largest canonical y that is not of small order', () async {
      final random = Random(525);
      for (var i = 0; i < 500; i++) {
        final pair = await cg.Ed25519().newKeyPairFromSeed(_bytes(random, 32));
        final publicKey = (await pair.extractPublicKey()).bytes;
        expect(ed25519KeyIsDegenerate(publicKey), isFalse, reason: 'key $i');
      }
      expect(ed25519KeyIsDegenerate(_le(_p - BigInt.two, 32)), isFalse);
      expect(ed25519KeyIsDegenerate(_le(BigInt.two, 32)), isFalse);
    });
  });

  group('one native key for a signing key', () {
    Ed25519JwtKey keyOf(List<int> seed, List<int> public) => Ed25519JwtKey(
      publicKey: List<int>.of(public),
      seed: List<int>.of(seed),
    );

    test('25 tokens, one native key; the tokens differ and verify', () async {
      final key = keyOf(seed1, public1);
      final codec = JwtCodec(keys: [key]);
      final tokens = <String>{};
      for (var i = 0; i < 25; i++) {
        tokens.add(await codec.sign({'sub': '$i'}));
      }
      expect(tokens, hasLength(25));
      expect(ed25519NativeKeysOf(key), 1);
      expect(ed25519DerivationsOf(key), 0);
      for (final token in tokens) {
        await codec.verify(token, checkTimes: false);
      }
    }, skip: unavailable);

    test('two keys, signing in turn, keep a native key each', () async {
      final first = keyOf(seed1, public1);
      final second = keyOf(seed2, public2);
      for (var i = 0; i < 3; i++) {
        expect(await signEd25519(first, first.seed!, const []), signature1);
        expect(
          await signEd25519(second, second.seed!, const [0x72]),
          signature2,
        );
      }
      expect(ed25519NativeKeysOf(first), 1);
      expect(ed25519NativeKeysOf(second), 1);
    }, skip: unavailable);

    test('a seed changed in place gets a new native key, and signs as the '
        'seed it holds now', () async {
      final key = keyOf(seed1, public1);
      expect(await signEd25519(key, key.seed!, const []), signature1);
      final first = ed25519NativeKeyOf(key)!;
      key.seed!.setAll(0, seed2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
      expect(ed25519NativeKeysOf(key), 2);
      // The key it replaced is freed at once, not left to the collector.
      expect(first.isFreed, isTrue);
      expect(ed25519NativeKeyOf(key)!.isFreed, isFalse);
      // Back to the first seed, one byte at a time: the last byte decides.
      key.seed!.setAll(0, seed1);
      key.seed![31] ^= 1;
      final other = await signEd25519(key, key.seed!, const []);
      expect(other, isNot(signature1));
      key.seed![31] ^= 1;
      expect(await signEd25519(key, key.seed!, const []), signature1);
      expect(ed25519NativeKeysOf(key), 4);
    }, skip: unavailable);

    test('a seed with elements outside 0..255 is the key of its low bytes, '
        'native key and all', () async {
      final key = keyOf([for (final byte in seed2) byte + 512], public2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
      key.seed!.setAll(0, seed2);
      expect(await signEd25519(key, key.seed!, const [0x72]), signature2);
      expect(ed25519NativeKeysOf(key), 1);
    }, skip: unavailable);

    test('a message the library will not take goes to the Dart '
        'implementation, and the native key stays', () async {
      final key = keyOf(seed1, public1);
      expect(await signEd25519(key, key.seed!, const []), signature1);
      ed25519UseNative = false;
      final reference = await signEd25519(Object(), seed1, const [256, 1]);
      ed25519UseNative = true;
      expect(await signEd25519(key, key.seed!, const [256, 1]), reference);
      expect(ed25519DerivationsOf(key), 1);
      expect(await signEd25519(key, key.seed!, const []), signature1);
      expect(ed25519NativeKeysOf(key), 1);
    }, skip: unavailable);

    test('a native key signs as its seed signs, until it is freed', () {
      final key = NativeEd25519.signingKey(seed1)!;
      expect(NativeEd25519.signWith(key, const []), signature1);
      expect(
        NativeEd25519.signWith(key, const [0x72]),
        NativeEd25519.sign(seed1, const [0x72]),
      );
      // A message with an element outside 0..255 is not signed.
      expect(NativeEd25519.signWith(key, const [256]), isNull);
      expect(NativeEd25519.signWith(key, const []), signature1);
      key.free();
      expect(key.isFreed, isTrue);
      expect(NativeEd25519.signWith(key, const []), isNull);
      key.free();
      expect(NativeEd25519.signingKey(seed1.sublist(1)), isNull);
      expect(NativeEd25519.signingKey([...seed1.sublist(1), 256]), isNull);
    }, skip: unavailable);

    test('the seed is read when the native key is built', () {
      final seed = Uint8List.fromList(seed1);
      final key = NativeEd25519.signingKey(seed)!;
      seed.setAll(0, seed2);
      expect(NativeEd25519.signWith(key, const []), signature1);
      key.free();
    }, skip: unavailable);

    test('random seeds, many messages each: the cached native key signs '
        'what the Dart implementation signs', () async {
      final random = Random(523);
      for (var k = 0; k < 20; k++) {
        final seed = List<int>.generate(32, (_) => random.nextInt(256));
        final key = Object();
        final reference = Object();
        for (var m = 0; m < 10; m++) {
          final message = List<int>.generate(
            random.nextInt(300),
            (_) => random.nextInt(256),
          );
          ed25519UseNative = false;
          final expected = await signEd25519(reference, seed, message);
          ed25519UseNative = true;
          expect(await signEd25519(key, seed, message), expected);
        }
        expect(ed25519NativeKeysOf(key), 1);
        expect(ed25519DerivationsOf(key), 0);
      }
    }, skip: unavailable);
  });

  group('JwtCodec with an Ed25519 key', () {
    DateTime clock() => DateTime.utc(2026, 11, 30, 12);
    // Produced by the code of before #523 (see jwt_ed25519_key_pair_test).
    const plainToken =
        'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCJ9.'
        'eyJpYXQiOjE3OTYwNDAwMDAsInN1YiI6IjQyIn0.'
        'LAyD0-ZWLb9ihrf949EXGJJWBvgAGKr8MRgdi_pVZub_78c4ODWr41j_uHKvMEUQ6WL-'
        'J177QjfxC1iO5UlnAg';

    for (final native in [true, false]) {
      final how = native ? 'with the library' : 'with the Dart implementation';

      test('$how: the token of before, and it verifies', () async {
        ed25519UseNative = native;
        final key = Ed25519JwtKey(publicKey: public1, seed: seed1);
        final codec = JwtCodec(keys: [key], clock: clock);
        expect(await codec.sign({'sub': '42'}), plainToken);
        expect(ed25519DerivationsOf(key), native ? 0 : 1);
        final verifier = JwtCodec(
          keys: [Ed25519JwtKey(publicKey: public1)],
          clock: clock,
        );
        expect((await verifier.verify(plainToken)).subject, '42');
      }, skip: native ? unavailable : null);

      test('$how: a changed signature, a changed payload and another key '
          'are refused', () async {
        ed25519UseNative = native;
        final verifier = JwtCodec(
          keys: [Ed25519JwtKey(publicKey: public1)],
          clock: clock,
        );
        final parts = plainToken.split('.');
        final signature = base64Url.decode(base64Url.normalize(parts[2]));
        signature[10] ^= 1;
        final forged = [
          parts[0],
          parts[1],
          base64Url.encode(signature).replaceAll('=', ''),
        ].join('.');
        final payload = base64Url
            .encode(utf8.encode('{"iat":1796040000,"sub":"43"}'))
            .replaceAll('=', '');
        for (final token in [forged, '${parts[0]}.$payload.${parts[2]}']) {
          await expectLater(
            verifier.verify(token),
            throwsA(isA<JwtException>()),
          );
        }
        final other = JwtCodec(
          keys: [Ed25519JwtKey(publicKey: public2)],
          clock: clock,
        );
        await expectLater(
          other.verify(plainToken),
          throwsA(isA<JwtException>()),
        );
      }, skip: native ? unavailable : null);
    }
  });
}

/// How the Dart implementation answers the Wycheproof signatures, by the
/// result the vectors give: every `valid` one verifies, no `invalid` one
/// does, and the `acceptable` ones (signatures some libraries refuse) all
/// verify.
const Map<String, int> _wycheproofTally = <String, int>{
  'valid: true': 117,
  'invalid: false': 52,
  'acceptable: true': 29,
  'not 64 bytes': 12,
};

/// How many of them have a key the library is asked about: all but the
/// signatures by a key of small order.
const int _wycheproofAskedOfLibrary = 190;

List<int> _hex(String text) => [
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
];

String _hexOf(List<int> bytes) =>
    bytes.map((b) => (b & 0xff).toRadixString(16).padLeft(2, '0')).join();

List<int> _bytes(Random random, int length) =>
    List<int>.generate(length, (_) => random.nextInt(256));

// Edwards25519 in affine coordinates, slow and plain: enough to build the
// points and signatures the tests above need, and independent of both
// implementations under test.

/// The field prime, 2^255 - 19.
final BigInt _p = (BigInt.one << 255) - BigInt.from(19);

/// The order of the base point.
final BigInt _order = BigInt.parse(
  '7237005577332262213973186563042994240857116359379907606001950938285454250989',
);

BigInt _inverse(BigInt value) => value.modPow(_p - BigInt.two, _p);

final BigInt _d = (-BigInt.from(121665) * _inverse(BigInt.from(121666))) % _p;

final BigInt _sqrtMinusOne = BigInt.two.modPow(
  (_p - BigInt.one) ~/ BigInt.from(4),
  _p,
);

typedef _Point = (BigInt x, BigInt y);

final _Point _identity = (BigInt.zero, BigInt.one);

final _Point _base = _decode(
  _le((BigInt.from(4) * _inverse(BigInt.from(5))) % _p, 32),
)!;

_Point _add(_Point a, _Point b) {
  final t = (_d * a.$1 * b.$1 * a.$2 * b.$2) % _p;
  return (
    ((a.$1 * b.$2 + b.$1 * a.$2) * _inverse(BigInt.one + t)) % _p,
    ((a.$2 * b.$2 + a.$1 * b.$1) * _inverse((BigInt.one - t) % _p)) % _p,
  );
}

_Point _multiply(BigInt scalar, _Point point) {
  var result = _identity;
  var doubled = point;
  var rest = scalar;
  while (rest > BigInt.zero) {
    if (rest.isOdd) {
      result = _add(result, doubled);
    }
    doubled = _add(doubled, doubled);
    rest >>= 1;
  }
  return result;
}

BigInt _int(List<int> littleEndian) => littleEndian.reversed.fold(
  BigInt.zero,
  (value, byte) => (value << 8) | BigInt.from(byte),
);

List<int> _le(BigInt value, int length) => List<int>.generate(
  length,
  (i) => ((value >> (8 * i)) & BigInt.from(255)).toInt(),
);

List<int> _encode(_Point point) {
  final bytes = _le(point.$2, 32);
  if (point.$1.isOdd) {
    bytes[31] |= 0x80;
  }
  return bytes;
}

/// The point [bytes] encode (y below p read as it is; the sign bit picks
/// x); null when no point has that y.
_Point? _decode(List<int> bytes) {
  final odd = bytes[31] & 0x80 != 0;
  final y = _int([...bytes.sublist(0, 31), bytes[31] & 0x7f]) % _p;
  final u = (y * y - BigInt.one) % _p;
  final v = (_d * y * y + BigInt.one) % _p;
  final square = (u * _inverse(v)) % _p;
  var x = square.modPow((_p + BigInt.from(3)) ~/ BigInt.from(8), _p);
  if ((x * x - square) % _p != BigInt.zero) {
    x = (x * _sqrtMinusOne) % _p;
  }
  if ((x * x - square) % _p != BigInt.zero) {
    return null;
  }
  if (x.isOdd != odd) {
    x = (_p - x) % _p;
  }
  return (x, y);
}

/// The eight points of small order: the multiples of one of order eight.
List<_Point> _smallOrderPoints() {
  final generator = _decode(
    _hex('c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a'),
  )!;
  final points = <_Point>[];
  var point = _identity;
  for (var i = 0; i < 8; i++) {
    points.add(point);
    point = _add(point, generator);
  }
  expect(point, _identity);
  return points;
}

/// Public keys no application should hold: the points of small order with
/// either sign bit, and y = p, p + 1, p + 2 written as they are.
List<List<int>> _degenerateKeys() => [
  for (final point in _smallOrderPoints()) ...[
    _encode(point),
    [..._encode(point)]..[31] ^= 0x80,
  ],
  for (var extra = 0; extra < 3; extra++) ...[
    _le(_p + BigInt.from(extra), 32),
    [..._le(_p + BigInt.from(extra), 32)]..[31] |= 0x80,
  ],
];

/// RFC 8032 signing written out, so that a point can be added to R.
final class _Signer {
  _Signer(List<int> seed) : _hash = crypto.sha512.convert(seed).bytes {
    final scalar = _hash.sublist(0, 32);
    scalar[0] &= 248;
    scalar[31] &= 127;
    scalar[31] |= 64;
    _scalar = _int(scalar);
    public = _encode(_multiply(_scalar, _base));
  }

  final List<int> _hash;
  late final BigInt _scalar;

  /// The public key of the seed.
  late final List<int> public;

  /// The signature of [message], with [added] added to its R.
  List<int> sign(List<int> message, _Point added) {
    final r =
        _int(crypto.sha512.convert([..._hash.sublist(32), ...message]).bytes) %
        _order;
    final encodedR = _encode(_add(_multiply(r, _base), added));
    final k =
        _int(
          crypto.sha512.convert([...encodedR, ...public, ...message]).bytes,
        ) %
        _order;
    return [...encodedR, ..._le((r + k * _scalar) % _order, 32)];
  }

  /// [encodedR] as R, with the S of r = 0: S = k * a.
  List<int> signWithR(List<int> message, List<int> encodedR) {
    final k =
        _int(
          crypto.sha512.convert([...encodedR, ...public, ...message]).bytes,
        ) %
        _order;
    return [...encodedR, ..._le((k * _scalar) % _order, 32)];
  }
}
