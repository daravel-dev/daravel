import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

/// A map for names out of a file, in the order in which they come. Whoever
/// made the file chose them, and may have chosen many that want the same
/// places of a map: here the places are secret.
Map<String, V> mapOfNames<V>() => LinkedHashMap(hashCode: _secretHash);

/// A set for such names.
Set<String> setOfNames() => LinkedHashSet(hashCode: _secretHash);

/// The value of a polynomial, whose coefficients are the characters of the
/// key, at a place that is drawn for each isolate, with its bits mixed. The
/// function has the place with it: a row that is handed to another isolate is
/// copied with the function, and with the places its keys have here.
final int Function(String key) _secretHash = secretHashAt(
  1 + math.Random.secure().nextInt((1 << 30) - 1),
);

/// The hash of an isolate that has drawn [place]; not private for the tests.
int Function(String key) secretHashAt(int place) =>
    (key) => _mixed(_hashAt(key, place));

/// [value], which is below 2^32, with its high bits brought into the low ones,
/// by two products and three shifts. No two values have one result.
///
/// A map takes the lowest bits of a hash code for the place of a key, and the
/// next free place when that is taken. Names that differ in a few characters
/// have values in a few rows with equal steps, and with some places that can
/// be drawn many of these rows lie over each other in the lowest bits.
int _mixed(int value) {
  // Odd, so that no two products are one, and below 2^27: they are below 2^59.
  const factor = 0x45D9F3B;
  final once = (value >> 16 ^ value) * factor & 0xFFFFFFFF;
  final twice = (once >> 16 ^ once) * factor & 0xFFFFFFFF;
  return twice >> 16 ^ twice;
}

int _hashAt(String key, int place) {
  var hash = 1;
  for (var i = 0; i < key.length; i++) {
    final sum = hash * place + key.codeUnitAt(i);
    // Modulo the prime 2^31 - 1, to a number below 2^32: the next product is
    // below 2^62.
    hash = (sum & _prime) + (sum >> 31);
  }
  return hash;
}

const int _prime = (1 << 31) - 1;

/// Whether the headings of a sheet collide: whoever made it can choose them to
/// want the same places of a map, and to fill one takes a time then that grows
/// with the square of their number. An application makes maps of its own with
/// the headings of each row, so a sheet with such ones is not read.
///
/// The places are counted as a map of Dart gives them: twice as many as keys at
/// least, doubled when it has too few, and the next free one for a key whose
/// own is taken.
final class HeadingPlaces {
  /// The hash codes at their places. A free place is 0, which no text has.
  Uint32List _places = Uint32List(16);
  int _keys = 0;

  /// The taken places that the keys met.
  int _taken = 0;

  /// Gives [key] a place, which is another than those before. Throws a
  /// [FormatException] when they met more than 32 taken ones each, where two
  /// are many for others.
  void add(String key) {
    if (_keys++ == _places.length >> 1) {
      final old = _places;
      _places = Uint32List(old.length * 2);
      for (final hashCode in old) {
        if (hashCode != 0) {
          _put(hashCode);
        }
      }
    }
    _put(key.hashCode);
    if (_taken > _keys * 32) {
      throw const FormatException('The sheet has headings that collide.');
    }
  }

  void _put(int hashCode) {
    final last = _places.length - 1;
    var at = hashCode * 3 & last;
    while (_places[at] != 0) {
      at = at + 1 & last;
      _taken++;
    }
    _places[at] = hashCode;
  }
}
