import 'dart:collection';
import 'dart:isolate';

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

  // The other isolate has a place of its own, and the map comes with those
  // its keys have here.
  group('in another isolate', () {
    test('a map finds its keys', () async {
      final map = LinkedHashMap<String, int>(hashCode: secretHash)
        ..addAll({for (var i = 0; i < 100; i++) 'key$i': i});
      final set = HashSet<Object>(hashCode: secretHash)..addAll([1, 2.5, 'x']);
      expect(
        await Isolate.run(
          () => (map['key7'], map.containsKey('key70'), set.contains(1.0)),
        ),
        (7, true, true),
      );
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
