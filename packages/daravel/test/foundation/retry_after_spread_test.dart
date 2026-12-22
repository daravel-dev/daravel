import 'dart:isolate';

import 'package:daravel/src/foundation/retry_after.dart';
import 'package:test/test.dart';

/// The isolates of a server refuse at the same moment: what each says first
/// must not be the same value.
void main() {
  test('isolates do not begin with the same value', () async {
    final answers = await Future.wait([
      for (var i = 0; i < 24; i++)
        Isolate.run(
          () => [for (var turn = 0; turn < 3; turn++) RetryAfterSpread.next()],
        ),
    ]);
    // By chance alone once in 3^23 runs.
    expect({for (final answer in answers) answer.first}, hasLength(isNot(1)));
    // Any three in a row are still one of each.
    for (final answer in answers) {
      expect(answer, unorderedEquals(['1', '2', '3']));
    }
  });
}
