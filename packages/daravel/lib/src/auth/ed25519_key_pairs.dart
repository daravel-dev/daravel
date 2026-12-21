import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as cg;
import 'package:meta/meta.dart';

import 'native_ed25519.dart';

/// Whether [signEd25519] and [verifyEd25519] may use [NativeEd25519].
/// Tests of the Dart implementation turn it off.
@visibleForTesting
bool ed25519UseNative = true;

/// What was derived for each signing key, kept beside the key: an
/// `Ed25519JwtKey` is `const` and has no field to hold it. An [Expando]
/// does not keep its keys alive, so the pair goes when the key does, and
/// there is one entry per key however many tokens it signs.
final Expando<_Derived> _derived = Expando<_Derived>('Ed25519 key pair');

/// The key pair of one signing key, and the seed bytes it came from.
final class _Derived {
  /// A copy of the seed [pair] was derived from; null until a derivation
  /// has succeeded.
  Uint8List? seed;

  /// The key pair of [seed].
  cg.SimpleKeyPair? pair;

  /// Derivations started for the key, the failed ones included.
  int derivations = 0;

  /// Whether [pair] is the key pair of [other]: the same bytes, each
  /// element read as `Uint8List.fromList` reads it (its low eight bits),
  /// which is what the pair was derived from.
  bool isOf(List<int> other) => _sameBytes(seed, other);
}

/// The native key of each signing key, kept beside the key as [_derived]
/// keeps the Dart key pair, and gone with it: the key is freed when it is
/// collected.
final Expando<_Native> _natives = Expando<_Native>('Ed25519 native key');

/// The native key of one signing key, and the seed bytes it came from.
final class _Native {
  /// A copy of the seed [key] was built from.
  Uint8List? seed;

  /// The native key of [seed].
  NativeEd25519Key? key;

  /// Native keys built for the key.
  int builds = 0;

  /// Whether [key] is the key of [other], read as [_Derived.isOf] reads it.
  bool isOf(List<int> other) => _sameBytes(seed, other);
}

/// Whether [other] holds the bytes of [mine], each element read as its low
/// eight bits; false without [mine]. In constant time for one length.
bool _sameBytes(Uint8List? mine, List<int> other) {
  if (mine == null || mine.length != other.length) {
    return false;
  }
  var difference = 0;
  for (var i = 0; i < mine.length; i++) {
    difference |= (mine[i] ^ other[i]) & 0xff;
  }
  return difference == 0;
}

/// The Ed25519 signature of [message] by [seed], the private seed of
/// [key] (the key object: what was derived is kept beside it).
///
/// Where [NativeEd25519] is available it signs, from the 32 bytes [seed]
/// holds when the signature is asked for (each element read as its low
/// eight bits). Its key is built at the first signature of [key] and kept
/// beside [key] for the later ones, as the Dart key pair is below: used
/// again only while [seed] holds the bytes it was built from, freed when
/// it is replaced or [key] is collected. The signature is the same as the
/// Dart implementation's, Ed25519 being deterministic. A seed that is not
/// 32 bytes, a message it will not take and any failure the library
/// reports go to the Dart implementation, which the rest describes.
///
/// Deriving the key pair from the seed is a scalar multiplication of its
/// own, so it is done at the first signature of [key] and the pair is used
/// again by the later ones. The signature is the same either way.
///
/// - The pair is used again only while [seed] still holds the bytes it was
///   derived from. The seed of a key is a list: one changed in place is
///   derived again. The seed is read when the signature is asked for,
///   before anything is awaited.
/// - Only a derived pair is kept, never a future and never a failure. A
///   seed that is not 32 bytes fails in every call that asks ([ArgumentError],
///   raised in that caller's own zone), and the next call derives again.
/// - Signatures asked for while a derivation is under way, the first of a
///   key or the one after any change of its seed, each derive for
///   themselves: no caller waits for what another one started, so no error
///   can be left in another caller's error zone.
/// - What is kept, a copy of the seed and its pair, lives as long as the
///   key object: a seed list overwritten in place does not remove it until
///   that key signs again or is collected.
Future<List<int>> signEd25519(
  Object key,
  List<int> seed,
  List<int> message,
) async {
  if (ed25519UseNative && NativeEd25519.available && seed.length == 32) {
    final signature = _signNatively(key, seed, message);
    if (signature != null) {
      return signature;
    }
  }
  final pair = await _keyPair(key, seed);
  return (await cg.Ed25519().sign(message, keyPair: pair)).bytes;
}

/// Whether [signature] is the Ed25519 signature of [message] by
/// [publicKey].
///
/// [NativeEd25519] answers where it is available, except for a public key
/// that [ed25519KeyIsDegenerate] tells (none a key pair has): there, and
/// where the library cannot answer, the Dart implementation does, as
/// before. A [publicKey] that is not 32 bytes fails with [ArgumentError],
/// as before.
Future<bool> verifyEd25519(
  List<int> publicKey,
  List<int> message,
  List<int> signature,
) async {
  if (ed25519UseNative &&
      NativeEd25519.available &&
      !ed25519KeyIsDegenerate(publicKey)) {
    final valid = NativeEd25519.verify(publicKey, message, signature);
    if (valid != null) {
      return valid;
    }
  }
  return cg.Ed25519().verify(
    message,
    signature: cg.Signature(
      signature,
      publicKey: cg.SimplePublicKey(publicKey, type: cg.KeyPairType.ed25519),
    ),
  );
}

/// The signature of [message] by [seed] with the native key kept for
/// [key], built first when there is none or [seed] no longer holds the
/// bytes it was built from (the key it replaces is freed). Null where the
/// library cannot sign: the Dart implementation does then.
Uint8List? _signNatively(Object key, List<int> seed, List<int> message) {
  final native = _natives[key] ??= _Native();
  var signing = native.key;
  if (signing == null || !native.isOf(seed)) {
    // A copy, so that the caller's list is never touched: what the key is
    // built from and compared with.
    final bytes = Uint8List.fromList(seed);
    final built = NativeEd25519.signingKey(bytes);
    if (built == null) {
      bytes.fillRange(0, bytes.length, 0);
      return null;
    }
    native.key?.free();
    native.seed?.fillRange(0, native.seed!.length, 0);
    native
      ..seed = bytes
      ..key = built
      ..builds += 1;
    signing = built;
  }
  return NativeEd25519.signWith(signing, message);
}

Future<cg.SimpleKeyPair> _keyPair(Object key, List<int> seed) async {
  final derived = _derived[key] ??= _Derived();
  final known = derived.pair;
  // This null check and the one in isOf say the same (set together): both stay.
  if (known != null && derived.isOf(seed)) {
    return known;
  }
  // The copy is taken before the first await: it is what the pair is
  // derived from and compared with, whatever happens to the list later.
  final bytes = Uint8List.fromList(seed);
  derived.derivations++;
  final pair = await cg.Ed25519().newKeyPairFromSeed(bytes);
  derived
    ..seed = bytes
    ..pair = pair;
  return pair;
}

/// How many times a key pair was derived for [key] by the Dart
/// implementation, failed derivations included. [NativeEd25519] derives
/// none.
@visibleForTesting
int ed25519DerivationsOf(Object key) => _derived[key]?.derivations ?? 0;

/// How many native keys were built for [key], the replaced ones included.
@visibleForTesting
int ed25519NativeKeysOf(Object key) => _natives[key]?.builds ?? 0;

/// The native key kept for [key], if one was built.
@visibleForTesting
NativeEd25519Key? ed25519NativeKeyOf(Object key) => _natives[key]?.key;
