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
}
