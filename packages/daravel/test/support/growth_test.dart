import 'dart:io';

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

  // Work of n items takes n microseconds here, but half as long again and
  // one more where they do not fit into the caches.
  group('a machine that is slower for each item of the large size', () {
    late int now;
    Growth? growth;
    var halt = Duration.zero;
    setUp(() => halt = Duration.zero);

    Work slower(int n) =>
        () => now += n > 1000 ? n * 5 ~/ 2 : n;

    Future<double> measure(
      Work Function(int n) prepare, {
      Work Function(int n)? linear,
    }) async {
      now = 0;
      growth = await measureGrowth(
        16000,
        prepare,
        limit: 2 * growthFactor,
        patience: const Duration(milliseconds: 200),
        linear: linear ?? slower,
        timer: () {
          sleep(halt);
          halt = Duration.zero;
          final began = now;
          return () => now - began;
        },
      );
      return growth!.ratio;
    }

    test('does not make linear work quadratic', () async {
      expect(await measure(slower), growthFactor, reason: growth!.spans);
      expect(growth!.large, 40000, reason: 'what it took, not less');
      expect(growth!.spans, contains('known to be linear'));
    });

    test('also when the machine halts for longer than the patience', () async {
      halt = const Duration(milliseconds: 250);
      expect(await measure(slower), growthFactor, reason: growth!.spans);
    });

    test('nor quadratic work linear', () async {
      final ratio = await measure((n) {
        final work = slower(n);
        return () {
          for (var i = 0; i < n; i += 1000) {
            work();
          }
          return now;
        };
      });
      expect(ratio, growthFactor * growthFactor, reason: growth!.spans);
    });

    test(
      'nor quadratic work linear when the linear one has a slow moment',
      () async {
        var turn = 0;
        expect(
          await measure(
            (n) =>
                () => now += n * n ~/ 1000,
            // Two to warm up, then its first turn: ten times as slow.
            linear: (n) =>
                () => now += n > 1000 && ++turn == 2 ? n * 10 : n,
          ),
          growthFactor * growthFactor,
          reason: growth!.spans,
        );
      },
    );
  });

  test('beside work known to be linear nothing else changes: it is not even '
      'measured where the growth is under the limit', () async {
    var asked = 0;
    final (:ratio, large: _, :spans) = await measureGrowth(
      160000,
      (n) {
        final items = [for (var i = 0; i < n; i++) i];
        return () => items.fold<int>(0, (sum, item) => sum ^ item);
      },
      linear: (n) =>
          () => asked++,
    );
    expect(ratio, lessThan(growthLimit), reason: spans);
    expect(asked, 0);
  });
}
