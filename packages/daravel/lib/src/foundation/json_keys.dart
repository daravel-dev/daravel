/// Finds the JSON objects whose keys collide in the maps they are read into.
///
/// A `Map` looks for a key from the place on that its hash code gives, until
/// it comes to the key or to a free place. `String.hashCode` is the same in
/// every process, so whoever writes the keys can choose them to want the
/// same places, and the time to fill the map then grows with the square of
/// their number. Ordinary keys do not: each meets a taken place or two
/// ([KeyIndex.mostTaken]).
library;

import 'dart:typed_data';

import 'key_index.dart';
import 'utf8_json.dart';

/// What the keys of one body may cost before they are looked at.
///
/// At the worst each key of an object is compared with all before it,
/// character by character. As long as that would be little for all the
/// objects of a body together, it does not matter what the keys are: up to
/// one object of about 600 short keys, or 40 objects of 100.
final class KeyAllowance {
  /// In characters to compare: about two milliseconds.
  int _left = 1 << 24;

  bool get isSpent => _left < 0;

  /// Takes the worst for [keys] keys in [bytes] bytes, and returns it. What
  /// was [spent] on them before is a part of it.
  ///
  /// A comparison takes as long as 64 characters before it comes to the
  /// first, and half of the keys are there already on average.
  int spend(int keys, int bytes, {int spent = 0}) {
    final worst = keys * (32 * keys + bytes);
    _left -= worst - spent;
    return worst;
  }
}

/// The keys of an object with more than [few], as they are read into its map.
final class ObjectKeys {
  /// For [_map], when it was given one more key than [few] and the body is
  /// read as far as [_from]. The [_allowance] is that of the whole body.
  ObjectKeys(this._map, this._allowance, this._from);

  /// An object of so many keys is not looked at in any case: if they all want
  /// one place, they still meet no more than [KeyIndex.mostTaken] others each.
  /// A power of two.
  static const int few = 64;

  final Map<String, Object?> _map;
  final KeyAllowance _allowance;
  final int _from;

  /// The keys that were read; one may come again.
  int _read = few;

  /// What they took from the allowance.
  int _spent = 0;

  /// Null as long as the keys are not looked at.
  KeyIndex? _index;

  /// Whether the keys collide, now that [key] was put into the map, which has
  /// [keys] of them, and the body is read as far as [at].
  @pragma('vm:prefer-inline')
  bool collide(String key, int keys, int at) {
    final index = _index;
    if (index != null) {
      index.add(key.hashCode, isNew: keys > index.keys);
      return index.isCrowded;
    }
    // At the first and every 64th after it: a few more do not matter.
    return _read++ & few - 1 == 0 && _collideBeyondAllowance(at);
  }

  bool _collideBeyondAllowance(int at) {
    end(at);
    if (!_allowance.isSpent) {
      return false;
    }
    return (_index = KeyIndex.of(_map.keys)).isCrowded;
  }

  /// Takes what the keys may have cost from the allowance, now that the body
  /// is read as far as [at].
  void end(int at) {
    if (_index == null) {
      _spent = _allowance.spend(_read, at - _from, spent: _spent);
    }
  }
}

/// Whether JSON of this [length] can have so many keys that it matters what
/// they are. Each but an empty one takes six characters at least, as in
/// `"a":1,`.
bool hasRoomForManyKeys(int length) =>
    (KeyAllowance()..spend(length ~/ 6, length)).isSpent;

/// Whether an object in the UTF-8 JSON [bytes] has keys that collide, for a
/// body that is not read by the `JsonReader`, which looks at them itself.
///
/// The text is not validated: what comes after a mistake is not decoded, so
/// it does not matter what is made of it here. Time and memory are linear
/// in the length of [bytes], with no recursion.
bool jsonKeysCollide(List<int> bytes) {
  if (!hasRoomForManyKeys(bytes.length)) {
    return false;
  }
  // Indexed through its own type, as in `jsonNesting`.
  final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  final length = data.length;
  if (!_mayHoldKeys(data)) {
    return false;
  }
  final allowance = KeyAllowance();
  // Where the keys of all open objects begin. Before those of each object
  // stands what [own] was outside of it.
  var starts = Uint32List(64);
  var end = 0;
  // Where the keys of the innermost open object are in [starts]; 0 for none.
  var own = 0;
  // The last string, as long as no colon came after it.
  var string = -1;
  for (var i = 0; i < length; i++) {
    switch (data[i]) {
      case _quote:
        string = i;
        i = _endOfString(data, i);
      case _colon:
        if (string < 0) {
          return false;
        }
        starts = _withRoom(starts, end);
        starts[end++] = string;
        string = -1;
      case _openObject:
        starts = _withRoom(starts, end);
        starts[end++] = own;
        own = end;
      case _closeObject:
        if (own == 0) {
          return false;
        }
        final keys = end - own;
        if (keys > ObjectKeys.few) {
          allowance.spend(keys, i - starts[own]);
          if (allowance.isSpent &&
              _collide(data, Uint32List.sublistView(starts, own, end))) {
            return true;
          }
        }
        end = own - 1;
        own = starts[end];
    }
  }
  return false;
}

/// Whether the JSON in [data] begins as an object or a list does: no other
/// value has a key in it.
bool _mayHoldKeys(Uint8List data) {
  for (final byte in data) {
    if (byte > 0x20) {
      // A byte order mark is skipped by whoever decodes the bytes.
      return byte == _openObject || byte == _openList || byte == _orderMark;
    }
  }
  return false;
}

/// [list], or a longer one that begins with it when [used] is all of it.
Uint32List _withRoom(Uint32List list, int used) =>
    used < list.length ? list : (Uint32List(used * 2)..setAll(0, list));

/// The closing quote of the string in [data] that is opened at [start], or
/// the end of the data.
int _endOfString(Uint8List data, int start) {
  var i = start + 1;
  for (; i < data.length; i++) {
    final byte = data[i];
    if (byte == _quote) {
      break;
    }
    if (byte == _backslash) {
      i++; // The escaped character, whatever it is.
    }
  }
  return i;
}

/// Whether the keys that begin at [starts] collide.
bool _collide(Uint8List data, Uint32List starts) {
  try {
    // Quickly, with each key for a new one. That will not do when many come
    // again: this index grows with them, and that of the map does not.
    final index = KeyIndex(ObjectKeys.few);
    var again = 0;
    for (final start in starts) {
      final hashCode = _stringAt(data, start).hashCode;
      if (index.has(hashCode)) {
        again++;
      }
      index.add(hashCode, isNew: true);
      if (index.isCrowded || again > ObjectKeys.few) {
        return _collideInMap(data, starts);
      }
    }
  } on FormatException {
    // The object is not decoded either.
  }
  return false;
}

/// The same, with a map to tell which of the keys come again.
bool _collideInMap(Uint8List data, Uint32List starts) {
  final index = KeyIndex(ObjectKeys.few);
  final map = <String, Object?>{};
  for (final start in starts) {
    final key = _stringAt(data, start);
    map[key] = null;
    index.add(key.hashCode, isNew: map.length > index.keys);
    if (index.isCrowded) {
      return true;
    }
  }
  return false;
}

/// The string in [data] that is opened at [start], as the decoder reads it.
String _stringAt(Uint8List data, int start) {
  final end = _endOfString(data, start);
  for (var i = start + 1; i < end; i++) {
    final byte = data[i];
    if (byte < 0x20 || byte >= 0x80 || byte == _backslash) {
      final string = Uint8List.sublistView(data, start, end + 1);
      return decodeUtf8Json(string)! as String;
    }
  }
  return String.fromCharCodes(data, start + 1, end);
}

const int _quote = 0x22;
const int _backslash = 0x5C;
const int _colon = 0x3A;
const int _openList = 0x5B;
const int _orderMark = 0xEF;
const int _openObject = 0x7B;
const int _closeObject = 0x7D;
