import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `distinct:ignore_case` against Laravel 13 itself, for what its regular
/// expression (`'/^'.preg_quote($value, '/').'$/iu'`, PCRE2) takes for the
/// same text: `fixtures/laravel_distinct_case_folding.json` was written by
/// `tool/validation/laravel_distinct_case_folding.php` with Laravel's
/// Validator, and Daravel must report the same items.
///
/// A fold row is `[status, code point, [folded code points], indexes with
/// an error]`: one per entry of Unicode 15.0's `CaseFolding.txt`, the code
/// point and its folding as the two items. Laravel takes them for the same
/// text for every entry of status C and S (simple folding), and for none
/// of status F (full folding: the sharp s and `ss`) or T (Turkic: the
/// dotless i). A named row is `[label, items, indexes with an error]`, the
/// items as lists of code points: PCRE's `$` also matches before a last
/// line feed, so `a` is reported next to `a` and a line feed, and the
/// item with the line feed is not. A list row is `[items, indexes with an
/// error]` for two to six items drawn from such texts: Laravel compares an
/// item with a few candidates of its group and not with every other item,
/// and the answer must be the same for more than two items.
void main() {
  final golden = jsonDecode(
    File('test/validation/fixtures/laravel_distinct_case_folding.json')
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final folds = (golden['folds']! as List<Object?>).cast<List<Object?>>();
  final named = (golden['named']! as List<Object?>).cast<List<Object?>>();
  final lists = (golden['lists']! as List<Object?>).cast<List<Object?>>();

  List<int> ints(Object? list) => (list! as List<Object?>).cast<int>();

  String hex(Iterable<int> points) => [
    for (final point in points)
      'U+${point.toRadixString(16).toUpperCase().padLeft(4, '0')}',
  ].join(' ');

  // The indexes of the items with an error, as the golden lists them.
  Future<List<int>> duplicates(List<String> items) async {
    final errors = await Validator(
      {'items': items},
      {'items.*': 'distinct:ignore_case'},
    ).run();
    return [for (final key in errors.keys) int.parse(key.substring(6))]..sort();
  }

  void expectNone(List<String> mismatches, int rows) => expect(
    mismatches,
    isEmpty,
    reason:
        '${mismatches.length} of $rows rows differ; the first ten:\n'
        '${mismatches.take(10).join('\n')}',
  );

  test('the golden is from Laravel 13, with every row', () {
    expect(golden['laravel'], startsWith('13.'));
    expect(folds, hasLength(1560));
    expect(named, hasLength(32));
    expect(lists, hasLength(600));
    expect(
      lists.where((row) => ints(row[1]).isNotEmpty),
      hasLength(287),
      reason: 'lists with a duplicate',
    );
    final byStatus = <String, int>{};
    for (final row in folds) {
      final status = row[0]! as String;
      byStatus[status] = (byStatus[status] ?? 0) + 1;
      // Simple folding and nothing else.
      expect(
        ints(row[3]),
        status == 'C' || status == 'S' ? [0, 1] : isEmpty,
        reason: '$status ${hex([row[1]! as int])}',
      );
    }
    expect(byStatus, {'C': 1426, 'S': 28, 'F': 104, 'T': 2});
  });

  for (final status in ['C', 'S', 'F', 'T']) {
    test('a code point and its folding of status $status', () async {
      final rows = folds.where((row) => row[0] == status).toList();
      final mismatches = <String>[];
      for (final row in rows) {
        final point = row[1]! as int;
        final folded = ints(row[2]);
        final expected = ints(row[3]);
        final actual = await duplicates([
          String.fromCharCode(point),
          String.fromCharCodes(folded),
        ]);
        if ('$actual' != '$expected') {
          mismatches.add(
            '${hex([point])} and ${hex(folded)}: '
            'Laravel $expected, Daravel $actual',
          );
        }
      }
      expectNone(mismatches, rows.length);
    });
  }

  test('a last line feed, the Turkish i and other named pairs', () async {
    final mismatches = <String>[];
    for (final row in named) {
      final items = [for (final item in row[1]! as List<Object?>) ints(item)];
      final expected = ints(row[2]);
      final actual = await duplicates([
        for (final item in items) String.fromCharCodes(item),
      ]);
      if ('$actual' != '$expected') {
        mismatches.add(
          '${row[0]} (${items.map(hex).join(' | ')}): '
          'Laravel $expected, Daravel $actual',
        );
      }
    }
    expectNone(mismatches, named.length);
  });

  test('lists of two to six items', () async {
    final mismatches = <String>[];
    for (final row in lists) {
      final items = [for (final item in row[0]! as List<Object?>) ints(item)];
      final expected = ints(row[1]);
      final actual = await duplicates([
        for (final item in items) String.fromCharCodes(item),
      ]);
      if ('$actual' != '$expected') {
        mismatches.add(
          '${items.map(hex).join(' | ')}: '
          'Laravel $expected, Daravel $actual',
        );
      }
    }
    expectNone(mismatches, lists.length);
  });
}
