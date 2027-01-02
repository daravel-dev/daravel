import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:test/test.dart';

/// A test of [count] cases that [body] makes by chance, each of a seed of its
/// own. The seeds are the same in every run; `DARAVEL_TEST_SEED` starts at
/// another one, and a failure says which to give it. [afterAll] looks at what
/// the cases had together.
void byChance(
  String name,
  int count,
  FutureOr<void> Function(Random random) body, {
  void Function()? afterAll,
}) {
  final first =
      int.tryParse(Platform.environment['DARAVEL_TEST_SEED'] ?? '') ?? 1;
  test(name, () async {
    for (var seed = first; seed < first + count; seed++) {
      try {
        await body(Random(seed));
      } on TestFailure catch (failure) {
        fail('DARAVEL_TEST_SEED=$seed\n${failure.message}');
      } on Object catch (error, stack) {
        Error.throwWithStackTrace(
          TestFailure('DARAVEL_TEST_SEED=$seed\n$error'),
          stack,
        );
      }
    }
    afterAll?.call();
  });
}

/// One of [values].
T oneOf<T>(Random random, List<T> values) =>
    values[random.nextInt(values.length)];
