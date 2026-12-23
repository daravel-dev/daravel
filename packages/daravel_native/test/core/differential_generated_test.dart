// Requests put together at random, to both engines, by the rule and the
// tables of differential_test.dart. In the suite a few hundred; for longer
// (which asks for a network of its own):
//
//     DARAVEL_DIFFERENTIAL_SECONDS=600 DARAVEL_DIFFERENTIAL_SEED=7 \
//       dart test test/core/differential_generated_test.dart
//
// DARAVEL_DIFFERENTIAL_CASE=<number> with the seed runs one of them.
@Timeout(Duration(hours: 3))
library;

import 'dart:io';

import 'package:test/test.dart';

import '../support/differential.dart';
import '../support/differential_cases.dart';
import '../support/differential_generator.dart';
import '../support/differential_run.dart';

void main() {
  int? number(String name) =>
      int.tryParse(Platform.environment['DARAVEL_DIFFERENTIAL_$name'] ?? '');

  final seconds = number('SECONDS');
  // The same in every run of the suite, so that it fails for what changed;
  // a long run takes one of its own.
  final seed =
      number('SEED') ??
      (seconds == null ? 133 : DateTime.now().millisecondsSinceEpoch ~/ 1000);

  test('seed $seed: nothing that no table knows', () async {
    print('seed $seed');
    if (seconds != null) needsOwnNetwork();
    final pair = await Pair.start();
    addTearDown(pair.stop);
    final watch = Stopwatch()..start();
    // With patience enough that hardly any is asked twice in the suite.
    final quiet = Duration(milliseconds: seconds == null ? 250 : 60);
    final known = <String, int>{};
    final wrong = <String>[];
    var ran = 0, served = 0;
    Iterable<int> numbers() sync* {
      if (number('CASE') case final one?) {
        yield one;
        return;
      }
      for (var n = 0; wrong.length < 5; n++) {
        if (seconds == null ? n == 300 : watch.elapsed.inSeconds >= seconds) {
          return;
        }
        yield n;
      }
    }

    await eachOf(numbers(), (n) async {
      final (one, cuts) = generated(seed, n);
      final verdict = await pair.compare(one, cuts: cuts, quiet: quiet);
      ran++;
      if (verdict.isServedAlike) served++;
      for (final reason in verdict.reasons) {
        known.update(reason.name, (count) => count + 1, ifAbsent: () => 1);
      }
      if (verdict.unknown.isEmpty) return;
      final (least, smaller) = await _least(pair, one, cuts);
      wrong.add('${verdict.story}\n\nthe least of it:\n${smaller.story}');
      print(least.name);
    });
    print(
      'seed $seed: $ran requests in ${watch.elapsed.inSeconds} s, $served '
      'served alike by both, ${Side.connections} connections, '
      '${pair.stalls} alike only when asked a third time; known differences:\n'
      '${(known.entries.toList()..sort((a, b) => b.value - a.value)).map((entry) => '  ${entry.value} ${entry.key}').join('\n')}',
    );
    // A generator whose requests are all refused would show nothing.
    if (number('CASE') == null) expect(served, greaterThan(ran ~/ 10));
    expect(wrong, isEmpty, reason: wrong.join('\n\n----\n\n'));
  }, skip: differentialUnavailable());
}

/// [one] with as many bytes taken out as leave a difference no table knows.
Future<(Case, Verdict)> _least(Pair pair, Case one, List<int> cuts) async {
  var best = one;
  var verdict = await pair.compare(one, cuts: cuts);
  Future<bool> better(Case next, List<int> cuts) async {
    final found = await pair.compare(next, cuts: cuts);
    if (found.unknown.isEmpty) return false;
    best = next;
    verdict = found;
    return true;
  }

  if (cuts.isNotEmpty && !await better(one, const [])) return (best, verdict);
  await better(Case(one.name, one.bytes), const []);
  for (var size = 32; size > 0; size ~/= 2) {
    for (var at = 0; at + size <= best.bytes.length;) {
      final less = [...best.bytes]..removeRange(at, at + size);
      if (!await better(Case(one.name, less, before: best.before), const [])) {
        at += size;
      }
    }
  }
  return (best, verdict);
}
