// The cases of differential_test.dart again, each cut into two writes at
// every byte: a parser that is fed in pieces has other paths than one that
// gets a request whole.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:test/test.dart';

import '../support/differential.dart';
import '../support/differential_cases.dart';
import '../support/differential_run.dart';
import '../support/differential_tables.dart';

void main() {
  if (differentialUnavailable() case final reason?) {
    test('the core and dart:io, cut', () {}, skip: reason);
    return;
  }
  final withFindings =
      Platform.environment['DARAVEL_DIFFERENTIAL_FINDINGS'] == '1';
  late Pair pair;
  var cuts = 0;
  setUpAll(() async => pair = await Pair.start());
  tearDownAll(() async {
    await pair.stop();
    print('[$cuts cuts on both engines]');
  });

  for (final one in cases) {
    final finding = findingOf(one.name, cut: true);
    test(one.name, () async {
      final wrong = <String>[];
      await eachOf([for (var i = 1; i <= one.all.length; i++) i], (at) async {
        if (wrong.length >= 3) return;
        cuts++;
        final verdict = await pair.compare(one, cuts: [at]);
        if (verdict.unknown.isNotEmpty || verdict.findings.isNotEmpty) {
          wrong.add(verdict.story);
        }
      });
      expect(wrong, isEmpty, reason: wrong.join('\n\n'));
    }, skip: finding == null || withFindings ? null : 'finding $finding');
  }
}
