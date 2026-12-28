import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/key_pattern.dart';
import 'package:test/test.dart';

/// [KeyPattern] decides as the regular expressions it replaces
/// (`[^.]*` per `*` for `distinct`, `.*` with `dotAll` for `in_array`), in
/// time linear in the key: those regexes backtracked quadratically on a
/// key with two `*` and a literal tail, cubically with three.
void main() {
  RegExp reference(String pattern, {required bool crossDots}) => RegExp(
    '^${pattern.split('*').map(RegExp.escape).join(crossDots ? '.*' : '[^.]*')}\$',
    dotAll: true,
    unicode: true,
  );

  test('the same as the regex on random keys and patterns', () {
    final random = Random(20261112);
    const keyParts = ['a', 'b', '.', '..', 'ab', '\n', '*', 'é', '\u{1F600}'];
    const patternParts = ['a', 'b', '.', '*', '**', '*.', '.*', 'ab', '\n'];
    String build(List<String> parts, int max) => [
      for (var i = random.nextInt(max + 1); i > 0; i--)
        parts[random.nextInt(parts.length)],
    ].join();
    var matched = 0;
    for (var i = 0; i < 50000; i++) {
      final pattern = build(patternParts, 6);
      final key = build(keyParts, 8);
      for (final crossDots in [false, true]) {
        final expected = reference(pattern, crossDots: crossDots).hasMatch(key);
        expect(
          KeyPattern(pattern, crossDots: crossDots).matches(key),
          expected,
          reason:
              'pattern ${pattern.codeUnits} key ${key.codeUnits} '
              'crossDots $crossDots',
        );
        if (expected) {
          matched++;
        }
      }
    }
    expect(matched, greaterThan(2000));
  });

  test('the same for one pattern and many paths, some of long keys', () {
    // What became of a long key is kept for the next path that has it.
    final random = Random(20261227);
    final keys = ['a', 'b', 'a' * 70, 'b' * 70, '${'a' * 70}b', 'ab' * 40];
    var matched = 0;
    for (final written in [
      '*', 'a*', '*b', '*.*', 'a*.*b', '*.b*.a*', '*ab*.*', '*.*.*.*b', //
      'a*b*.b', '${'a' * 70}.*',
    ]) {
      final whole = KeyPattern(written, crossDots: true);
      final parts = KeyPattern(written, crossDots: false);
      for (var i = 0; i < 500; i++) {
        final path = [
          for (var n = 1 + random.nextInt(4); n > 0; n--)
            keys[random.nextInt(keys.length)],
        ];
        final dotted = path.join('.');
        var state = whole.start;
        for (final (depth, key) in path.indexed) {
          state = whole.readKey(
            depth == 0 ? state : whole.readDot(state),
            key,
            depth,
          );
        }
        final expected = reference(written, crossDots: true).hasMatch(dotted);
        expect(whole.isMatch(state), expected, reason: '$written: $dotted');
        if (path.length == parts.length) {
          expect(
            path.indexed.every((part) => parts.matchesPart(part.$1, part.$2)),
            reference(written, crossDots: false).hasMatch(dotted),
            reason: '$written: $dotted',
          );
        }
        if (expected) {
          matched++;
        }
      }
    }
    expect(matched, inInclusiveRange(1000, 4000));
  });

  // How many times as long [run] takes with 16 times [n] as with [n]: 16
  // when it is linear, 256 when it is quadratic. The limit of 64 is four
  // times away from both.
  //
  // The small size runs 16 times in one timed span, so the two spans of
  // linear work are about as long and a busy machine takes about as much
  // from each (#583, #1018). The spans take turns, and the fastest of each
  // size counts: interruptions only ever add time. While the ratio is over
  // the limit after five turns, it pauses and goes on, up to 25 turns;
  // quadratic work stays over it, and is not measured for longer than 10
  // seconds.
  const limit = 64;
  Future<({double ratio, String spans})> growth(
    int n,
    FutureOr<void> Function(int n) run,
  ) async {
    Future<int> micros(int n, int times) async {
      final watch = Stopwatch()..start();
      for (var i = 0; i < times; i++) {
        await run(n);
      }
      return max(watch.elapsedMicroseconds, 1);
    }

    final total = Stopwatch()..start();
    await micros(n, 16);
    await micros(16 * n, 1);
    var small = 1 << 62;
    var large = 1 << 62;
    double ratio() => 16 * large / small;
    for (var turn = 0; turn < 25; turn++) {
      if (turn > 0 && turn % 5 == 0) {
        if (ratio() < limit) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      small = min(small, await micros(n, 16));
      large = min(large, await micros(16 * n, 1));
      if (total.elapsed > const Duration(seconds: 10)) {
        break;
      }
    }
    return (
      ratio: ratio(),
      spans: '16 times $n: $small µs, once ${16 * n}: $large µs',
    );
  }

  test('the measure tells quadratic work (the regex) from linear', () async {
    final regex = reference('a.*.b.*.c', crossDots: true);
    final quadratic = await growth(125, (n) => regex.hasMatch('a${'.b' * n}x'));
    expect(quadratic.ratio, greaterThan(limit), reason: quadratic.spans);
  });

  // Through the validator, as a client's key reaches the pattern. The keys
  // hold no dot: the dot of a key is never the dot of a pattern (#832), so
  // a key of `.b.b.b` fails at the first one, whatever the matcher costs.
  // The key for three stars is short: the regex took 4 seconds for 1 000
  // characters, and hours for 16 000.
  for (final (name, base, attribute, rule, key) in [
    ('two stars', 1000, 'item', 'in_array:a*b*c', (int n) => 'a${'b' * n}x'),
    ('three stars', 64, 'item', 'in_array:a*b*b*c', (int n) => 'a${'b' * n}x'),
    (
      'a literal tail that does not match',
      1000,
      'item',
      'in_array:a*b*c',
      (int n) => 'a${'b' * n}cd',
    ),
    ('distinct', 1000, 'a*b*c', 'distinct', (int n) => 'a${'b' * n}x'),
  ]) {
    test('linear in the length of a key: $name', () async {
      final (:ratio, :spans) = await growth(
        base,
        (n) => Validator({attribute: 1, key(n): 1}, {attribute: rule}).run(),
      );
      expect(ratio, lessThan(limit), reason: spans);
    });
  }
}
