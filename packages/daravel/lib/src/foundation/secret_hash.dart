import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// The hash code of [key], a text or a number of the input, for a map of many
/// that the client writes: `HashMap(hashCode: secretHash)`.
///
/// `hashCode` of a text or a number is the same in every process, so whoever
/// writes the values can choose them to want the same places of a map, and the
/// time to fill it then grows with the square of their number. This one is the
/// value of a polynomial, whose coefficients are the characters of the text or
/// the bits of the number, at a place that is drawn for each isolate: two
/// texts, or two whole numbers, that were chosen without knowing it have one
/// hash code with a probability of at most their length in 2^30. The bits of
/// the value are mixed then ([_mixed]).
///
/// The whole text is read each time, where Dart keeps the `hashCode` of a text
/// with it: a map that is asked for one key again and again has a
/// [newSecretHash].
///
/// A map that is handed to another isolate is copied with the places its keys
/// have, and with this function. So the function has its place with it, and is
/// not one that asks the isolate it runs in.
final int Function(Object? key) secretHash = secretHashAt(
  1 + Random.secure().nextInt((1 << 30) - 1),
);

/// [secretHash] for one map or set, which keeps the hash code of the last long
/// text: a name of the input may be as long as all that is below it together,
/// and is looked for once for each value there.
int Function(Object? key) newSecretHash() {
  final hashOf = secretHash;
  String? last;
  var hash = 0;
  return (key) {
    if (key is! String || key.length < 64) {
      return hashOf(key);
    }
    if (!identical(key, last)) {
      hash = hashOf(key);
      last = key;
    }
    return hash;
  };
}

/// The [secretHash] of an isolate that has drawn [place].
@visibleForTesting
int Function(Object? key) secretHashAt(int place) =>
    (key) => _mixed(_hashAt(key, place));

/// [value] with its high bits brought into the low ones, by two products and
/// three shifts. Two values from 0 to 2^32 - 1 have two results.
///
/// A map takes the lowest bits of a hash code for the place of a key, and a
/// linked one the next free place when that is taken. Names that differ in a
/// few characters have values in a few rows with equal steps, and with some
/// places that can be drawn many of these rows lie over each other in the
/// lowest bits.
int _mixed(int value) {
  // Odd, so that no two products are one, and below 2^27: they are below 2^59.
  const factor = 0x45D9F3B;
  final once = (value >> 16 ^ value) * factor & 0xFFFFFFFF;
  final twice = (once >> 16 ^ once) * factor & 0xFFFFFFFF;
  return twice >> 16 ^ twice;
}

int _hashAt(Object? key, int place) {
  switch (key) {
    case null:
      return 0;
    case final String text:
      final length = text.length;
      var hash = 1;
      for (var i = 0; i < length; i++) {
        final sum = hash * place + text.codeUnitAt(i);
        // Modulo the prime 2^31 - 1, to a number below 2^32: the next
        // product is below 2^62.
        hash = (sum & _prime) + (sum >> 31);
      }
      return hash;
    case final int number:
      return _ofBits(number, place);
    // Equal numbers have one hash code: `1` and `1.0` are equal, `0.0` and
    // `-0.0` as well.
    case final double number:
      if (number.truncateToDouble() == number &&
          number >= -_twoTo63 &&
          number < _twoTo63) {
        return _ofBits(number.toInt(), place);
      }
      _double[0] = number;
      return _ofBits(_bits[0], place);
    default:
      return key.hashCode;
  }
}

int _ofBits(int bits, int place) {
  var hash = 1;
  for (var shift = 0; shift < 64; shift += 30) {
    final sum = hash * place + (bits >>> shift & 0x3FFFFFFF);
    hash = (sum & _prime) + (sum >> 31);
  }
  return hash;
}

const int _prime = (1 << 31) - 1;

/// The first whole number that an [int] cannot hold.
const double _twoTo63 = 9223372036854775808;

final Float64List _double = Float64List(1);
final Int64List _bits = Int64List.sublistView(_double);
