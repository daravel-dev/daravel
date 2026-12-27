import 'dart:collection';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/secret_hash.dart';
import 'package:test/test.dart';

void main() {
  test('equal keys have one hash code, also a whole number and its double', () {
    const twoTo63 = 9223372036854775808.0;
    for (final (one, other) in <(Object, Object)>[
      ('text', String.fromCharCodes('text'.codeUnits)),
      (7, 7.0),
      (0, -0.0),
      (0.0, -0.0),
      (-3, -3.0),
      (1 << 53, 9007199254740992.0),
      (-1 << 63, -twoTo63),
      (0.5, 1 / 2),
      (twoTo63, 2 * (twoTo63 / 2)),
      (BigInt.two, BigInt.from(2)),
      (true, true),
    ]) {
      expect(one, other);
      expect(secretHash(one), secretHash(other), reason: '$one');
    }
  });

  test('a map that keeps the last long key has the same hash codes', () {
    final hashOf = newSecretHash();
    final long = 'x' * 64;
    for (final key in [long, long, '$long ', 'x' * 64, 'x', null, 7, long]) {
      expect(hashOf(key), secretHash(key));
    }
  });

  // With the plain value of the polynomial, a few thousand names with a number
  // each met more than ten taken places for about one place in twelve that is
  // drawn, and hundreds for one in two thousand.
  group('wherever the hash is drawn, a key soon finds a free place: ', () {
    for (final (label, keyOf) in <(String, Object Function(int))>[
      ('names with a number', (i) => 'r$i'),
      ('names with a number inside', (i) => 'items.$i.name'),
      (
        'names of two characters',
        (i) => String.fromCharCodes([0x4e00 + (i >> 5), 0x4e00 + (i & 31)]),
      ),
      (
        'names with another last character',
        (i) => 'r${String.fromCharCode(0x4e00 + i)}',
      ),
      ('whole numbers', (i) => i),
      ('whole numbers far from each other', (i) => i << 40),
      ('numbers with a half', (i) => i + 0.5),
    ]) {
      test(label, () {
        final keys = [for (var i = 0; i < 1024; i++) keyOf(i)];
        final random = Random(1);
        for (var round = 0; round < 2000; round++) {
          final place = 1 + random.nextInt((1 << 30) - 1);
          // 1.5 for each key where chance alone gives the places.
          expect(
            _placesAsked(keys.map(secretHashAt(place)).toList()),
            lessThan(2.5 * keys.length),
            reason: 'drawn: $place',
          );
        }
      });
    }
  });

  // The other isolate has a place of its own, and the map comes with those
  // its keys have here.
  group('in another isolate', () {
    test('a map finds its keys', () async {
      final long = 'x' * 100;
      for (final hashCode in [secretHash, newSecretHash()]) {
        final map = LinkedHashMap<String, int>(hashCode: hashCode)
          ..addAll({for (var i = 0; i < 100; i++) 'key$i': i, long: 100});
        final set = HashSet<Object>(hashCode: hashCode)
          ..addAll([1, 2.5, 'x', long]);
        expect(
          await Isolate.run(
            () => (map['key7'], map[long], map['x$long'], set.contains(1.0)),
          ),
          (7, 100, null, true),
        );
      }
    });

    test('validated data finds its keys', () async {
      final data = {
        'kind': 'x',
        'settings': {for (var i = 0; i < 40; i++) 'k$i': i},
      };
      final validated = await Validator(data, {
        'settings': 'required',
        'settings.k3': 'exclude_if:kind,x',
      }).validate();
      final settings = validated.toMap()['settings']! as Map<String, Object?>;
      expect(settings, hasLength(39));
      expect(await Isolate.run(() => (settings['k7'], settings['k3'])), (
        7,
        null,
      ));
    });
  });
}

/// How many places a map of Dart asks for keys with [hashCodes], until each
/// has a free one: there are twice as many as keys, the first to ask is that
/// of three times the hash code, and the next stands behind it.
int _placesAsked(List<int> hashCodes) {
  final last = 2 * hashCodes.length - 1;
  final taken = Uint8List(last + 1);
  var asked = 0;
  for (final hashCode in hashCodes) {
    var at = 3 * hashCode & last;
    asked++;
    while (taken[at] == 1) {
      at = at + 1 & last;
      asked++;
    }
    taken[at] = 1;
  }
  return asked;
}
