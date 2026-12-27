import 'dart:typed_data';

/// The index of a map, filled as `dart:_compact_hash` fills it: with twice
/// as many places as keys at least, doubled when it has too few, and the
/// next free place for a key whose own is taken.
final class KeyIndex {
  /// One with room for [keys] keys.
  KeyIndex(int keys) : _places = Uint32List(1 << (2 * keys - 1).bitLength);

  /// One that holds the keys of a map, in their order there.
  factory KeyIndex.of(Iterable<String> keys) {
    final index = KeyIndex(keys.length);
    for (final key in keys) {
      index.add(key.hashCode, isNew: true);
    }
    return index;
  }

  /// As many taken places the keys of an object may meet, for each key.
  ///
  /// Of ordinary keys (numbers, dates, UUIDs, words of any script, addresses,
  /// names that begin or end alike) no more than 2 were seen from a thousand
  /// keys on, and 5.5 in a million objects of 33. The most were 19, for half
  /// a million keys that are all pairs of two rows of characters, as each
  /// ideograph behind each of 24 others.
  static const int mostTaken = 32;

  /// The hash codes of the keys at their places. A free place is 0, which no
  /// text has.
  Uint32List _places;

  /// The keys that have a place.
  int get keys => _keys;
  int _keys = 0;

  /// The keys that were read; one may come again.
  int _read = 0;

  /// The taken places that they met, also those when the index grew.
  int _taken = 0;

  /// Whether the keys want the same places far beyond chance.
  bool get isCrowded => _taken > _read * mostTaken;

  /// Whether a key with this [hashCode] has a place: the same one, or one of
  /// the few that have it by chance.
  bool has(int hashCode) {
    final places = _places;
    final last = places.length - 1;
    var at = hashCode * 3 & last;
    while (places[at] != 0) {
      if (places[at] == hashCode) {
        return true;
      }
      at = at + 1 & last;
    }
    return false;
  }

  /// Looks for the place of a key, and gives it to one that [isNew]. One that
  /// came before is followed to the next free place: the map stops at the
  /// key, but which of those with its hash code that is cannot be told here.
  ///
  /// Returns how many taken places the key met.
  int add(int hashCode, {required bool isNew}) {
    if (isNew && _keys++ == _places.length >> 1) {
      final old = _places;
      _places = Uint32List(old.length * 2);
      // Not in the order of the map, which makes no difference to the sum.
      for (var i = 0; i < old.length; i++) {
        if (old[i] != 0) {
          _places[_free(old[i])] = old[i];
        }
      }
    }
    _read++;
    final before = _taken;
    final free = _free(hashCode);
    if (isNew) {
      _places[free] = hashCode;
    }
    return _taken - before;
  }

  @pragma('vm:prefer-inline')
  int _free(int hashCode) {
    final places = _places;
    final last = places.length - 1;
    var at = hashCode * 3 & last;
    while (places[at] != 0) {
      at = at + 1 & last;
      _taken++;
    }
    return at;
  }
}
