import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as cg;
import 'package:meta/meta.dart';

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
  bool isOf(List<int> other) {
    final mine = seed;
    if (mine == null || mine.length != other.length) {
      return false;
    }
    var difference = 0;
    for (var i = 0; i < mine.length; i++) {
      difference |= (mine[i] ^ other[i]) & 0xff;
    }
    return difference == 0;
  }
}

/// The Ed25519 signature of [message] by [seed], the private seed of
/// [key] (the key object: what was derived is kept beside it).
///
/// Deriving the key pair from the seed is a scalar multiplication of its
/// own, so it is done at the first signature of [key] and the pair is used
/// again by the later ones. The signature is the same either way: Ed25519
/// is deterministic.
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
  final pair = await _keyPair(key, seed);
  return (await cg.Ed25519().sign(message, keyPair: pair)).bytes;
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

/// How many times a key pair was derived for [key], failed derivations
/// included.
@visibleForTesting
int ed25519DerivationsOf(Object key) => _derived[key]?.derivations ?? 0;
