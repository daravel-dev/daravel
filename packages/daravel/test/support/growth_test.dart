import 'package:test/test.dart';

import 'growth.dart';

/// The measure behind every "linear in the length" test: it has to see
/// quadratic work, or all of them would pass whatever the code does.
void main() {
  // Quadratic work is measured until the patience ends.
  const patience = Duration(seconds: 2);

  test('quadratic work is over the limit, a regular expression', () async {
    final trailing = RegExp(r'/+$');
    final (:ratio, large: _, :spans) = await measureGrowth(3200, (n) {
      final text = 'x${'/' * n}y';
      return () => trailing.hasMatch(text);
    }, patience: patience);
    expect(ratio, greaterThan(growthLimit), reason: spans);
  });

  test('quadratic work is over the limit, asynchronous', () async {
    final (:ratio, large: _, :spans) = await measureGrowth(1600, (n) {
      final items = [for (var i = 0; i < n; i++) i];
      return () async {
        await null;
        return items.where((item) => !items.contains(item)).length;
      };
    }, patience: patience);
    expect(ratio, greaterThan(growthLimit), reason: spans);
  });

  test('linear work is under it, also one too short to time once', () async {
    for (final n in [160, 160000]) {
      await expectLinear(n, (n) {
        final items = [for (var i = 0; i < n; i++) i];
        return () => items.fold<int>(0, (sum, item) => sum ^ item);
      });
    }
  });

  // A machine of its own: work of n items takes n microseconds, or twice as
  // long and more while the machine is busy.
  test('a quiet moment that only the small size had does not make linear '
      'work quadratic', () async {
    var now = 0;
    var spans = 0;
    final (:ratio, large: _, spans: said) = await measureGrowth(
      16000,
      (n) =>
          () => now += spans <= 3 ? n : n * 5 ~/ 2,
      limit: 2 * growthFactor,
      patience: const Duration(milliseconds: 200),
      timer: () {
        // Two to warm up, then the first turn begins with the small size.
        spans++;
        final began = now;
        return () => now - began;
      },
    );
    expect(ratio, growthFactor, reason: said);
  });
}
