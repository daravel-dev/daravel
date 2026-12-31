import 'dart:math';

import 'package:daravel/src/database/orm/relation_map.dart';
import 'package:test/test.dart';

void main() {
  test('random changes: what an ordinary map has, in its order', () {
    final random = Random(38);
    const names = ['author', 'posts', 'tags'];
    for (var round = 0; round < 2000; round++) {
      var map = RelationMap();
      final plain = <String, Object?>{};
      for (var step = 0; step < 6; step++) {
        // Not the same object as the literal.
        final name = String.fromCharCodes(names[random.nextInt(3)].codeUnits);
        switch (random.nextInt(8)) {
          case 0:
            expect(map.remove(name), plain.remove(name));
          case 1 when random.nextInt(4) == 0:
            map.clear();
            plain.clear();
          case 2:
            final before = map;
            map = RelationMap.of(before);
            before['other'] = 1;
            before.remove(name);
          default:
            final value = random.nextBool() ? null : step;
            map[name] = value;
            plain[name] = value;
        }
        expect(map, plain);
        expect(map.keys.toList(), plain.keys.toList());
        expect(map.values.toList(), plain.values.toList());
        expect(
          [for (final e in map.entries) (e.key, e.value)],
          [for (final e in plain.entries) (e.key, e.value)],
        );
        final walked = <(String, Object?)>[];
        map.forEach((name, value) => walked.add((name, value)));
        expect(walked, [for (final e in plain.entries) (e.key, e.value)]);
        expect(map.length, plain.length);
        expect(map.isEmpty, plain.isEmpty);
        expect(map.isNotEmpty, plain.isNotEmpty);
        for (final name in [...names, 'other', null, 1]) {
          expect(map[name], plain[name]);
          expect(map.containsKey(name), plain.containsKey(name));
        }
        if (map.only case final only?) {
          expect(plain, {only: map.first});
        }
      }
    }
  });

  test('one relation is the only one until there is another', () {
    final map = RelationMap();
    expect(map.only, isNull);
    map['author'] = null;
    expect((map.only, map.first), ('author', null));
    map['author'] = 7;
    expect((map.only, map.first), ('author', 7));
    map['tags'] = 1;
    expect(map.only, isNull);
    expect(map, {'author': 7, 'tags': 1});
  });
}
