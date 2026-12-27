import 'dart:collection';
import 'dart:math' as math;

/// A map for names out of a file, in the order in which they come. Whoever
/// made the file chose them, and may have chosen many that want the same
/// places of a map: here the places are secret.
Map<String, V> mapOfNames<V>() => LinkedHashMap(hashCode: _secretHash);

/// A set for such names.
Set<String> setOfNames() => LinkedHashSet(hashCode: _secretHash);

/// The value of a polynomial, whose coefficients are the characters of the
/// key, at a place that is drawn for each isolate. The function has it with
/// it: a row that is handed to another isolate is copied with the function,
/// and with the places its keys have here.
final int Function(String key) _secretHash = _secretHashAt(
  1 + math.Random.secure().nextInt((1 << 30) - 1),
);

int Function(String key) _secretHashAt(int place) =>
    (key) => _hashAt(key, place);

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
