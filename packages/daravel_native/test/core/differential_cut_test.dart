// The cases of differential_test.dart again, each cut into two writes: a
// parser that is fed in pieces has other paths than one that gets a request
// whole. In the suite a few are cut at every byte and each of the others at
// one; for all of them at every byte (67,000 connections, so it asks for a
// network of its own):
//
//     DARAVEL_DIFFERENTIAL_CUTS=all \
//       dart test test/core/differential_cut_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:test/test.dart';

import '../support/differential.dart';
import '../support/differential_cases.dart';
import '../support/differential_run.dart';
import '../support/differential_tables.dart';

/// Cut at every byte in the suite too.
const Set<String> _whole = {
  'length 5',
  'chunks',
  'chunked, then length',
  'last line, bare LF',
};

void main() {
  if (differentialUnavailable() case final reason?) {
    test('the core and dart:io, cut', () {}, skip: reason);
    return;
  }
  final withFindings =
      Platform.environment['DARAVEL_DIFFERENTIAL_FINDINGS'] == '1';
  final all = Platform.environment['DARAVEL_DIFFERENTIAL_CUTS'] == 'all';
  // With patience enough that hardly any is asked twice in the suite.
  final quiet = Duration(milliseconds: all ? 60 : 250);
  late Pair pair;
  var cuts = 0;
  setUpAll(() async {
    if (all) needsOwnNetwork();
    pair = await Pair.start();
  });
  tearDownAll(() async {
    await pair.stop();
    print('[$cuts cuts on both engines, ${Side.connections} connections]');
  });

  for (final (index, one) in cases.indexed) {
    final finding = findingOf(one.name, cut: true);
    test(one.name, () async {
      final wrong = <String>[];
      final length = one.all.length;
      final places = all || _whole.contains(one.name)
          ? [for (var i = 1; i <= length; i++) i]
          // Spread over the cases, and the same in every run.
          : [1 + index * 37 % length];
      await eachOf(places, (at) async {
        if (wrong.length >= 3) return;
        cuts++;
        final verdict = await pair.compare(one, cuts: [at], quiet: quiet);
        if (verdict.unknown.isNotEmpty || verdict.findings.isNotEmpty) {
          wrong.add(verdict.story);
        }
      });
      expect(wrong, isEmpty, reason: wrong.join('\n\n'));
    }, skip: finding == null || withFindings ? null : 'finding $finding');
  }
}
