import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_excel/src/names.dart';
import 'package:test/test.dart';

void main() {
  // As the core's secret_hash_test.dart has it, whose hash this one is.
  group('wherever the hash is drawn, a name soon finds a free place: ', () {
    for (final (label, nameOf) in <(String, String Function(int))>[
      ('with a number', (i) => 'r$i'),
      ('with a number inside', (i) => 'column $i (new)'),
      (
        'of two characters',
        (i) => String.fromCharCodes([0x4e00 + (i >> 5), 0x4e00 + (i & 31)]),
      ),
      (
        'with another last character',
        (i) => 'r${String.fromCharCode(0x4e00 + i)}',
      ),
    ]) {
      test(label, () {
        final names = [for (var i = 0; i < 1024; i++) nameOf(i)];
        final random = Random(1);
        for (var round = 0; round < 2000; round++) {
          final place = 1 + random.nextInt((1 << 30) - 1);
          // 1.5 for each name where chance alone gives the places.
          expect(
            _placesAsked(names.map(secretHashAt(place)).toList()),
            lessThan(2.5 * names.length),
            reason: 'drawn: $place',
          );
        }
      });
    }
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
